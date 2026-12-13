import AVFoundation
import HexDictation
import UIKit

/// A device measurement, run only when Term is launched with `-HexBench
/// <folder>`: a folder in Documents holding manifest.json
/// (`{"clips":[{"id","audio","text","terms","set"}]}`, audio paths relative
/// to the folder). Once Parakeet and the cleanup tagger are ready (the
/// download and first load logged), every clip goes through
/// `HexDictation.dictate` with Hex's defaults and its terms as the
/// vocabulary, once with Parakeet and once with Apple Speech; with
/// `-HexBenchHosted <count>`, the first `count` clips also go through
/// OpenRouter as dictation sends them, with the saved key. Each clip and
/// engine is a line of results.jsonl beside the manifest; a last log line says it is done.
enum HexBench {
  struct Manifest: Decodable {
    let clips: [Clip]
  }

  struct Clip: Decodable {
    let id: String
    let audio: String
    let terms: [String]?
  }

  struct Result: Encodable {
    let id: String
    /// `parakeetV2`, `appleSpeech` or `hosted:<model>`.
    let engine: String
    let text: String
    /// What the speech model wrote (OpenRouter: before its cleanup).
    let heard: String
    let audioSeconds: Double
    let transcribeSeconds: Double
    let cleanupSeconds: Double
    /// From the samples to the text, all of it (OpenRouter: the round trips).
    let totalSeconds: Double
    let taggerRan: Bool
    /// Why the clip has no text, when dictating it threw.
    var error: String? = nil

    enum CodingKeys: String, CodingKey {
      case id, engine, text, heard, error
      case audioSeconds = "audio_s", transcribeSeconds = "transcribe_s", cleanupSeconds = "cleanup_s"
      case totalSeconds = "total_s", taggerRan = "tagger_ran"
    }
  }

  @MainActor
  static func runIfAsked() {
    let arguments = ProcessInfo.processInfo.arguments
    func value(_ flag: String) -> String? {
      arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
    guard let name = value("-HexBench") else { return }
    let folder = URL.documentsDirectory.appending(path: name, directoryHint: .isDirectory)
    let hosted = value("-HexBenchHosted").flatMap(Int.init) ?? 0
    let openRouter = hosted > 0 ? Dictation.openRouter() : nil
    let cleanup = hosted > 0 ? Dictation.openRouterCleanup() : nil
    let model = AppSettings.shared.voiceModel
    // A screen that locks mid-run would suspend it.
    UIApplication.shared.isIdleTimerDisabled = true
    Task.detached(priority: .userInitiated) {
      do {
        try await run(folder, hosted: openRouter.map { (count: hosted, transcriber: $0, cleanup: cleanup, model: model) })
      } catch {
        DiagnosticLog.record(.voice, "bench", "failed=\(DiagnosticLog.name(String(describing: error)))")
      }
      await MainActor.run {
        UIApplication.shared.isIdleTimerDisabled = false
        // Back to what Settings › Voice has.
        if AppSettings.shared.voiceEngine == .onDevice { HexDictation.prepare(engine: .parakeetV2) }
      }
      DiagnosticLog.flush()
    }
  }

  private typealias Hosted = (count: Int, transcriber: Transcriber, cleanup: DictationCleanup?, model: String)

  private static func run(_ folder: URL, hosted: Hosted?) async throws {
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
    let clips = try manifest.clips.map { clip in (clip, try samples(folder.appending(path: clip.audio))) }
    DiagnosticLog.record(.voice, "bench", "clips=\(clips.count) folder=\(DiagnosticLog.name(folder.lastPathComponent))")
    let out = folder.appending(path: "results.jsonl")
    try Data().write(to: out)
    let file = try FileHandle(forWritingTo: out)
    defer { try? file.close() }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func write(_ result: Result) throws {
      try file.write(contentsOf: encoder.encode(result) + Data("\n".utf8))
    }

    let parakeet = await prepareModels()
    for engine in [SpeechEngineKind.parakeetV2, .appleSpeech] {
      if engine == .appleSpeech {
        HexDictation.prepare(engine: .appleSpeech)
        _ = await until { $0.engine == .appleSpeech }
      }
      var total = 0.0
      for (clip, samples) in clips {
        let start = ContinuousClock.now
        if engine == .parakeetV2, let parakeet {
          try write(failure(clip, samples, engine: engine.rawValue, parakeet, since: start))
          continue
        }
        do {
          let result = try await HexDictation.dictate(samples, preferences: DictationPreferences(vocabulary: clip.terms ?? []))
          let seconds = (ContinuousClock.now - start) / .seconds(1)
          total += seconds
          try write(Result(id: clip.id, engine: result.engine.rawValue, text: result.text, heard: result.heard,
                           audioSeconds: audio(samples), transcribeSeconds: result.transcribeSeconds,
                           cleanupSeconds: result.cleanupSeconds, totalSeconds: seconds, taggerRan: result.taggerRan))
        } catch {
          try write(failure(clip, samples, engine: engine.rawValue, error.localizedDescription, since: start))
        }
      }
      DiagnosticLog.record(.voice, "bench", "engine=\(engine.rawValue) clips=\(clips.count) total_s=\(DiagnosticLog.seconds(total))")
    }

    if let hosted {
      for (clip, samples) in clips.prefix(hosted.count) {
        let start = ContinuousClock.now
        do {
          try write(await openRouter(clip, samples, hosted))
        } catch {
          try write(failure(clip, samples, engine: "hosted:\(hosted.model)", error.localizedDescription, since: start))
        }
      }
      DiagnosticLog.record(.voice, "bench", "engine=hosted:\(hosted.model) clips=\(min(hosted.count, clips.count))")
    }
    DiagnosticLog.record(.voice, "bench", "done results=\(DiagnosticLog.name(out.path(percentEncoded: false)))")
  }

  /// A clip with no text: its line says why, and the run goes on.
  private static func failure(_ clip: Clip, _ samples: [Float], engine: String, _ reason: String,
                              since start: ContinuousClock.Instant) -> Result {
    DiagnosticLog.record(.voice, "bench", "clip-failed engine=\(engine) reason=\(DiagnosticLog.name(reason))")
    return Result(id: clip.id, engine: engine, text: "", heard: "", audioSeconds: audio(samples), transcribeSeconds: 0,
                  cleanupSeconds: 0, totalSeconds: (ContinuousClock.now - start) / .seconds(1), taggerRan: false,
                  error: reason)
  }

  /// Waits for Parakeet's download and first load, then the cleanup
  /// tagger's, logging each; returns why Parakeet can't run, if it can't.
  private static func prepareModels() async -> String? {
    let start = ContinuousClock.now
    var loading: ContinuousClock.Instant?
    HexDictation.prepare(engine: .parakeetV2)
    let status = await until { status in
      switch status.speechModel {
      case .preparing:
        if loading == nil { loading = .now }
        return false
      case .failed, .unavailable: return true
      case .ready: return status.engine == .parakeetV2
      case .notDownloaded, .downloading, .downloaded: return false
      }
    }
    let ready = ContinuousClock.now
    var parakeet: String?
    switch status?.speechModel {
    case .failed(let message)?, .unavailable(let message)?:
      parakeet = message
      DiagnosticLog.record(.voice, "bench", "parakeet failed=\(DiagnosticLog.name(message))")
    default:
      DiagnosticLog.record(.voice, "bench", "parakeet download_s=\(DiagnosticLog.seconds(((loading ?? ready) - start) / .seconds(1))) "
        + "load_s=\(DiagnosticLog.seconds((ready - (loading ?? ready)) / .seconds(1)))")
    }
    let tagger = await until { status in
      switch status.cleanupModel {
      case .ready, .failed, .unavailable: true
      case .notDownloaded, .downloading, .downloaded, .preparing: false
      }
    }
    DiagnosticLog.record(.voice, "bench", "tagger ready=\(tagger?.cleanupModel == .ready) "
      + "s=\(DiagnosticLog.seconds((ContinuousClock.now - ready) / .seconds(1)))")
    return parakeet
  }

  /// The first status, now or later, that `done` takes; nil if the updates end first.
  private static func until(_ done: (HexStatus) -> Bool) async -> HexStatus? {
    for await status in HexDictation.statusUpdates() where done(status) { return status }
    return nil
  }

  /// A clip as dictation through OpenRouter sends it: its silences cut, set
  /// to one level, in parts; each transcribed, then the whole cleaned up when Settings › Voice has that on.
  private static func openRouter(_ clip: Clip, _ samples: [Float], _ hosted: Hosted) async throws -> Result {
    let start = ContinuousClock.now
    var recording = Recording()
    _ = recording.append(samples)
    let words = DictationWords.bounded(clip.terms ?? [])
    var heard = ""
    var transcribing = 0.0
    for part in recording.parts() {
      let url = FileManager.default.temporaryDirectory.appending(path: "bench-\(UUID().uuidString).m4a")
      try SpeechAudio.m4a(part[...]).write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let sent = ContinuousClock.now
      let transcript = try await hosted.transcriber.transcribe(url, words: words) {}
      transcribing += (ContinuousClock.now - sent) / .seconds(1)
      heard += DictatedText.typed(DictatedText.clean(transcript.text), continuing: !heard.isEmpty)
    }
    var text = heard
    var cleaning = 0.0
    if let cleanup = hosted.cleanup, !heard.isEmpty {
      let sent = ContinuousClock.now
      text = await cleanup.clean(heard, vocabulary: words).text
      cleaning = (ContinuousClock.now - sent) / .seconds(1)
    }
    return Result(id: clip.id, engine: "hosted:\(hosted.model)", text: text, heard: heard, audioSeconds: audio(samples),
                  transcribeSeconds: transcribing, cleanupSeconds: cleaning,
                  totalSeconds: (ContinuousClock.now - start) / .seconds(1), taggerRan: false)
  }

  private static func audio(_ samples: [Float]) -> Double { Double(samples.count) / Double(Recording.sampleRate) }

  /// An audio file as dictation hears it: 16 kHz mono.
  static func samples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let format = MicrophoneCapture.format
    guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          let converter = AVAudioConverter(from: file.processingFormat, to: format)
    else { throw CocoaError(.featureUnsupported) }
    try file.read(into: input)
    let capacity = AVAudioFrameCount(Double(input.frameLength) * format.sampleRate / file.processingFormat.sampleRate) + 4_096
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw CocoaError(.featureUnsupported) }
    var fed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if fed {
        status.pointee = .endOfStream
        return nil
      }
      fed = true
      status.pointee = .haveData
      return input
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
  }
}
