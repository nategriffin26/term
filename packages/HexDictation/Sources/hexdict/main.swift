// hexdict: Hex's dictation on the Mac, through the same engines and pipeline the apps use, for
// measurement and checks. Build it in release: `swift build -c release`.
import AVFoundation
import Darwin
import Foundation
import HexDictation

let usage = """
    usage:
      hexdict transcribe --manifest <json> --out <jsonl> [--engine parakeet-v2|apple]
                         [--style polished|casual|notes|verbatim] [--no-cleanup] [--vocabulary "A,B"]
      hexdict prepare [--engine parakeet-v2|apple]
      hexdict memory --audio <file>
    options for every command: [--models <dir>] (default ~/Library/Application Support/HexDictation/Models)

    transcribe: manifest {"clips":[{"id","audio":"/abs/path.wav|.m4a|.flac","text","terms":["Quillbrook"],"set"}]}.
      Each clip's terms join --vocabulary as its custom vocabulary. The first clip runs once to warm
      the engine before any is timed. Writes one JSON row per clip to --out:
      {"id","engine","text","heard","audio_s","transcribe_s","cleanup_s","total_s","tagger_ran"} ("error" when it failed).
    prepare: downloads and loads the engine and the cleanup tagger, and says how long the load took.
    memory: phys_footprint and Neural Engine memory idle, with Parakeet V2 loaded, at their peak
      during a transcription of --audio, and after unload.
    """

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Options {
    var command = ""
    var manifest: URL?
    var out: URL?
    var audio: URL?
    var engine = SpeechEngineKind.parakeetV2
    var preferences = DictationPreferences()
    var vocabulary: [String] = []

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        guard let command = rest.popFirst(), ["transcribe", "prepare", "memory"].contains(command) else {
            throw Failure(usage)
        }
        self.command = command
        func value(_ flag: String) throws -> String {
            guard let value = rest.popFirst() else { throw Failure("\(flag) needs a value\n\n\(usage)") }
            return value
        }
        while let flag = rest.popFirst() {
            switch flag {
            case "--manifest": manifest = URL(fileURLWithPath: try value(flag))
            case "--out": out = URL(fileURLWithPath: try value(flag))
            case "--audio": audio = URL(fileURLWithPath: try value(flag))
            case "--models": HexModels.directory = URL(fileURLWithPath: try value(flag), isDirectory: true)
            case "--engine":
                let name = try value(flag)
                guard let engine = SpeechEngineKind(name: name) else { throw Failure("unknown engine \(name)\n\n\(usage)") }
                self.engine = engine
            case "--style":
                let name = try value(flag)
                guard let style = DictationStyle(rawValue: name) else { throw Failure("unknown style \(name)\n\n\(usage)") }
                preferences.style = style
            case "--no-cleanup": preferences.cleanUp = false
            case "--vocabulary":
                vocabulary = try value(flag).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            default: throw Failure("unknown option \(flag)\n\n\(usage)")
            }
        }
        switch command {
        case "transcribe":
            guard manifest != nil, out != nil else { throw Failure("transcribe needs --manifest and --out\n\n\(usage)") }
        case "memory":
            guard audio != nil else { throw Failure("memory needs --audio\n\n\(usage)") }
            guard engine != .appleSpeech else { throw Failure("memory measures Parakeet V2\n\n\(usage)") }
        default:
            break
        }
    }
}

extension SpeechEngineKind {
    init?(name: String) {
        switch name {
        case "parakeet-v2": self = .parakeetV2
        case "apple": self = .appleSpeech
        default: return nil
        }
    }

    var name: String {
        switch self {
        case .parakeetV2: "parakeet-v2"
        case .appleSpeech: "apple"
        }
    }
}

func note(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

func seconds(_ duration: Duration) -> Double {
    let (seconds, attoseconds) = duration.components
    return Double(seconds) + Double(attoseconds) / 1e18
}

func rounded(_ value: Double) -> Double {
    (value * 10_000).rounded() / 10_000
}

/// An audio file as 16 kHz mono Float32, the samples dictation takes.
func readSamples(_ url: URL) throws -> [Float] {
    guard let file = try? AVAudioFile(forReading: url) else { throw Failure("can't read audio at \(url.path)") }
    guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
          let converter = AVAudioConverter(from: file.processingFormat, to: target),
          let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw Failure("can't read \(url.path)")
    }
    converter.downmix = true
    try file.read(into: input)
    var samples: [Float] = []
    samples.reserveCapacity(Int(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1)
    var fed = false
    while true {
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 160_000) else { throw Failure("out of memory") }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        if let error { throw error }
        samples.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        if status == .endOfStream || status == .error || output.frameLength == 0 { break }
    }
    return samples
}

/// What macOS counts against the process, and the Neural Engine's memory outside it.
func footprint() -> (footprint: Double, neural: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    let megabyte = 1_048_576.0
    return (
        Double(info.phys_footprint) / megabyte,
        Double(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed) / megabyte
    )
}

func describe(_ state: ModelState) -> String {
    switch state {
    case .notDownloaded(let wait): wait.map { "waiting for \($0.rawValue)" } ?? "not downloaded"
    case .downloading(let received, let total): "downloading \(received * 100 / max(total, 1))%"
    case .downloaded: "downloaded"
    case .preparing: "preparing"
    case .ready: "ready"
    case .failed(let message): "failed: \(message)"
    case .unavailable(let message): "unavailable: \(message)"
    }
}

/// Prepares `engine` and waits until it and (with cleanup on) the tagger are ready; returns the
/// speech model's load time (from "preparing" to "ready"), nil for Apple Speech.
func prepareAndWait(_ engine: SpeechEngineKind, cleanup: Bool) async throws -> Double? {
    let clock = ContinuousClock()
    let started = clock.now
    var loadStarted: ContinuousClock.Instant?
    var loadSeconds: Double?
    var lastNote = ""
    HexDictation.prepare(engine: engine)
    for await status in HexDictation.statusUpdates() {
        let line = "speech: \(describe(status.speechModel)), cleanup tagger: \(describe(status.cleanupModel))"
        if line != lastNote {
            note(String(format: "[%6.1f s] ", seconds(clock.now - started)) + line)
            lastNote = line
        }
        var speechDone = engine == .appleSpeech
        if engine != .appleSpeech {
            switch status.speechModel {
            case .ready:
                if loadSeconds == nil {
                    loadSeconds = loadStarted.map { seconds(clock.now - $0) } ?? 0
                }
                speechDone = true
            case .preparing:
                if loadStarted == nil { loadStarted = clock.now }
            case .failed(let message), .unavailable(let message):
                throw Failure("speech model: \(message)")
            case .notDownloaded(let wait?):
                // Before the first connection report it waits for Wi-Fi; give the report a moment.
                _ = Task {
                    try await Task.sleep(for: .seconds(5))
                    if case .notDownloaded(wait) = await HexDictation.status().speechModel {
                        note("hexdict: the speech model waits for \(wait.rawValue)")
                        exit(1)
                    }
                }
            case .notDownloaded(nil), .downloading, .downloaded:
                break
            }
        }
        var cleanupDone = !cleanup
        switch status.cleanupModel {
        case .ready, .failed, .unavailable, .notDownloaded(waitingFor: .some):
            cleanupDone = true
        case .notDownloaded(nil), .downloading, .downloaded, .preparing:
            break
        }
        if speechDone, cleanupDone { return loadSeconds }
    }
    throw Failure("status updates ended")
}

struct Manifest: Decodable {
    struct Clip: Decodable {
        let id: String
        let audio: String
        let terms: [String]?
    }

    let clips: [Clip]
}

struct Row: Encodable {
    let id: String
    let engine: String
    let text: String
    let heard: String
    let audio_s: Double
    let transcribe_s: Double
    let cleanup_s: Double
    let total_s: Double
    let tagger_ran: Bool
    var error: String?
}

func transcribe(_ options: Options) async throws {
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: options.manifest!))
    guard let first = manifest.clips.first else { throw Failure("the manifest has no clips") }
    let loadSeconds = try await prepareAndWait(options.engine, cleanup: options.preferences.cleanUp)
    if let loadSeconds { note(String(format: "load: %.2f s", loadSeconds)) }

    func preferences(_ clip: Manifest.Clip) -> DictationPreferences {
        var preferences = options.preferences
        preferences.vocabulary = options.vocabulary + (clip.terms ?? [])
        return preferences
    }

    let clock = ContinuousClock()
    let warm = clock.now
    _ = try? await HexDictation.dictate(try readSamples(URL(fileURLWithPath: first.audio)), preferences: preferences(first))
    note(String(format: "warm-up: %.2f s", seconds(clock.now - warm)))

    FileManager.default.createFile(atPath: options.out!.path, contents: nil)
    let out = try FileHandle(forWritingTo: options.out!)
    defer { try? out.close() }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    for clip in manifest.clips {
        let row: Row
        do {
            let samples = try readSamples(URL(fileURLWithPath: clip.audio))
            let audioSeconds = Double(samples.count) / 16_000
            let started = clock.now
            let result = try await HexDictation.dictate(samples, preferences: preferences(clip))
            let total = seconds(clock.now - started)
            row = Row(
                id: clip.id, engine: result.engine.name, text: result.text, heard: result.heard,
                audio_s: rounded(audioSeconds), transcribe_s: rounded(result.transcribeSeconds),
                cleanup_s: rounded(result.cleanupSeconds), total_s: rounded(total), tagger_ran: result.taggerRan
            )
            note(String(
                format: "%@ %@ %.1f s audio, transcribe %.3f s, cleanup %.3f s%@\n  heard: %@\n  text:  %@",
                clip.id, result.engine.name, audioSeconds, result.transcribeSeconds, result.cleanupSeconds,
                result.taggerRan ? " (tagger)" : "", result.heard, result.text
            ))
        } catch {
            row = Row(
                id: clip.id, engine: options.engine.name, text: "", heard: "", audio_s: 0, transcribe_s: 0,
                cleanup_s: 0, total_s: 0, tagger_ran: false, error: "\(error)"
            )
            note("\(clip.id) failed: \(error)")
        }
        out.write(try encoder.encode(row) + Data("\n".utf8))
    }
}

func prepare(_ options: Options) async throws {
    let loadSeconds = try await prepareAndWait(options.engine, cleanup: options.preferences.cleanUp)
    if let loadSeconds {
        print(String(format: "%@ loaded in %.2f s", options.engine.name, loadSeconds))
        return
    }
    // Apple Speech says nothing in the status: one second of silence installs its assets and
    // readies its analyzer.
    let clock = ContinuousClock()
    let started = clock.now
    _ = try await HexDictation.dictate([Float](repeating: 0, count: 16_000), preferences: options.preferences)
    print(String(format: "apple ready in %.2f s", seconds(clock.now - started)))
}

func memory(_ options: Options) async throws {
    let samples = try readSamples(options.audio!)
    let idle = footprint()
    _ = try await prepareAndWait(options.engine, cleanup: options.preferences.cleanUp)
    try await Task.sleep(for: .seconds(1))
    let loaded = footprint()

    let peak = Peak()
    let sampler = Task.detached {
        while !Task.isCancelled {
            peak.record(footprint())
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
    let result = try await HexDictation.dictate(samples, preferences: options.preferences)
    sampler.cancel()
    peak.record(footprint())
    let during = peak.value

    await HexDictation.unload()
    try await Task.sleep(for: .seconds(2))
    let after = footprint()

    let report: [String: Any] = [
        "engine": result.engine.name,
        "audio_s": rounded(Double(samples.count) / 16_000),
        "transcribe_s": rounded(result.transcribeSeconds),
        "footprint_mb": [
            "idle": rounded(idle.footprint), "loaded": rounded(loaded.footprint),
            "during_peak": rounded(during.footprint), "after_unload": rounded(after.footprint),
        ],
        "neural_mb": [
            "idle": rounded(idle.neural), "loaded": rounded(loaded.neural),
            "during_peak": rounded(during.neural), "after_unload": rounded(after.neural),
        ],
        "text": result.text,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
}

/// The highest footprint seen.
final class Peak: @unchecked Sendable {
    private let lock = NSLock()
    private var highest: (footprint: Double, neural: Double) = (0, 0)

    func record(_ reading: (footprint: Double, neural: Double)) {
        lock.withLock {
            highest = (max(highest.footprint, reading.footprint), max(highest.neural, reading.neural))
        }
    }

    var value: (footprint: Double, neural: Double) { lock.withLock { highest } }
}

HexModels.directory = URL.homeDirectory.appending(path: "Library/Application Support/HexDictation/Models", directoryHint: .isDirectory)
do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    switch options.command {
    case "transcribe": try await transcribe(options)
    case "prepare": try await prepare(options)
    default: try await memory(options)
    }
    await HexDictation.unload()
} catch let failure as Failure where failure.description.contains("usage:") {
    note(failure.description)
    exit(2)
} catch {
    note("hexdict: \(error)")
    exit(1)
}
