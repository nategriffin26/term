import AVFoundation
import HexDictation
import Network
import UIKit

extension Notification.Name {
  /// Posted on the main thread when `Dictation.shared.state` or `note` changes.
  static let voiceStateChanged = Notification.Name("VoiceStateChanged")
}

/// Where dictated text goes: the terminal or Improve sheet the microphone was turned on in.
@MainActor
protocol DictationTarget: AnyObject {
  /// Where input typed here goes now; nil at the local prompt.
  var dictationDestination: DictationDestination? { get }
  /// Types a recording's text at the cursor.
  func typeDictation(_ text: String)
  /// Says what went wrong (the microphone refused, the key rejected).
  func dictationNotice(_ text: String)
  /// Settings › Voice: there is no OpenRouter key yet, or the strip's failure is fixed there.
  func dictationNeedsSettings()
  /// Takes dictated text with its line breaks (the Improve note); a terminal
  /// takes one line, so dictation never presses Enter.
  var dictationKeepsLineBreaks: Bool { get }
}

extension DictationTarget {
  var dictationKeepsLineBreaks: Bool { false }
}

/// Where a terminal's input goes: a tmux session on a host, or, while the
/// session's name is not known, one connection to the host.
struct DictationDestination {
  let host: UUID
  let tmuxSession: String?
  weak var connection: AnyObject?
  /// Input typed now reaches the host: false while the connection is lost or
  /// being replaced (an SSH channel drops what is sent then, and a reconnect
  /// starts a new session that never sees it).
  var acceptsInput = true

  /// Whether text said into `self` may be typed into `now`: the same tmux
  /// session on the same host (a reconnect into it included), or, with no
  /// session known, the very same connection.
  func admits(_ now: DictationDestination?) -> Bool {
    guard let now, now.host == host else { return false }
    if let tmuxSession { return now.tmuxSession == tmuxSession }
    return connection != nil && now.connection === connection
  }
}

/// Voice to text for the Smart Keys mic key. Records from the tap that
/// starts listening to the tap that stops it, and the buffer being filled
/// then, sending nothing meanwhile. On this iPhone (Settings › Voice's
/// default), the recording goes as recorded to Hex's speech model and
/// cleanup (`HexDictation`). Through OpenRouter, it is cut of its clearly
/// silent stretches, set to one level, cut at pauses into parts of a minute
/// at most, sent when the speech classifier hears speech anywhere in it
/// (less any part it is sure holds none), transcribed two parts at a time,
/// and cleaned up when that is on (`DictationCleanup`; the transcript itself
/// when that fails). Either way its text types once, in order with every
/// other recording's. A recording with no speech types nothing and says so.
/// Speech is never dropped: it waits on disk until its text is out, and a
/// part that failed (or a recording the speech model couldn't take yet)
/// keeps its place and goes again on its own schedule, when the network
/// returns or the speech model is ready, on coming back to the app, or on a
/// tap. Text whose terminal now shows another session goes to the clipboard instead.
/// A Return or Send while speech said into its terminal or note is heard or
/// on its way (`finish`) stops listening into it and goes once all of that
/// speech has typed there.
@MainActor
final class Dictation {
  static let shared = Dictation(transcriber: Dictation.openRouter, cleanup: Dictation.openRouterCleanup, onDevice: {
    AppSettings.shared.voiceEngine == .onDevice ? AppSettings.shared.dictationPreferences : nil
  }, words: { AppSettings.shared.dictationWords })

  private(set) var state = VoiceState.idle {
    didSet { if state != oldValue { NotificationCenter.default.post(name: .voiceStateChanged, object: self) } }
  }
  /// What the strip says for a moment: text went to the clipboard, or a recording held no speech.
  private(set) var note: VoiceNote? {
    didSet { if note != oldValue { NotificationCenter.default.post(name: .voiceStateChanged, object: self) } }
  }
  var isListening: Bool { capture != nil }
  /// The microphone did not start; tapping the strip or the mic tries again.
  private var microphoneFailed = false

  private let transcriber: @MainActor () -> Transcriber?
  /// Cleanup as Settings › Voice has it now; nil when it is off.
  private let cleanup: @MainActor () -> DictationCleanup?
  /// Settings › Voice's style, switches and words for dictation on this iPhone; nil while it has OpenRouter.
  private let onDevice: @MainActor () -> DictationPreferences?
  /// Hex's speech model and cleanup.
  private let engine: OnDeviceDictation
  /// The words to get right, for OpenRouter's transcription and cleanup.
  private let words: @MainActor () -> [String]
  private let microphone: MicrophoneFactory
  private let startDeadline: Duration
  private let spool: SpeechSpool
  private let pasteboard: UIPasteboard
  private weak var target: DictationTarget?
  /// Where the recording's text goes: the target's input when listening started.
  private var destination = Destination(view: nil, place: nil)
  private var capture: Microphone?
  private var startTimer: Task<Void, Never>?
  private var recording = Recording()
  /// This listening's on-device preferences, as Settings › Voice had them when it started; nil through OpenRouter.
  private var preferences: DictationPreferences?
  /// Stopped recordings whose microphone is still handing over its last buffer, by listening.
  private var finishing: [Int: Finishing] = [:]
  private var heard = HeardLevels()
  private let gate = SpeechGate()
  private var queue = TranscriptQueue<Destination>()
  /// Where the stopped recordings the speech classifier is still judging go, oldest first.
  private var judging: [Destination] = []
  /// The on-device recording Hex's engine is turning into text; the next waits for it.
  private var dictating: Task<Void, Never>?
  /// Counts listenings, so a microphone's late answer reaches only its own.
  private var run = 0
  private var path: NWPathMonitor?
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid
  private var retryTimer: Task<Void, Never>?
  private var noteTimer: Task<Void, Never>?
  /// Looks again in a second whether held text's terminal can take it.
  private var holdTimer: Task<Void, Never>?
  /// What dictation last put on the clipboard, while nothing else replaced
  /// it: text copied next is added to it rather than replacing it.
  private var copied: (text: String, changeCount: Int)?
  /// Returns and Sends waiting for the speech said into their target (`finish`).
  private var sends: [Send] = []

  /// Makes the microphone: samples arrive on the audio thread; the failure, on the main actor.
  typealias MicrophoneFactory = @MainActor (_ onSamples: @escaping @Sendable ([Float]) -> Void,
                                            _ onFailure: @escaping @MainActor @Sendable () -> Void) -> Microphone

  /// A recording's samples (16 kHz mono) to the text to type, on this iPhone.
  typealias OnDeviceDictation = @Sendable ([Float], DictationPreferences) async throws -> DictationResult

  /// A recording's terminal, and where that terminal's input went when listening started.
  struct Destination {
    weak var view: DictationTarget?
    let place: DictationDestination?
    /// For the recording's log line; none for speech left from an earlier launch.
    var timing: DictationTiming?
    /// How a recording dictated on this iPhone is turned into text; nil through OpenRouter.
    var preferences: DictationPreferences?
  }

  /// A stopped listening's recording, until the microphone's last buffer is in.
  private struct Finishing {
    var recording: Recording
    let destination: Destination
    let preferences: DictationPreferences?
    let stopped: ContinuousClock.Instant
  }

  /// A Return or Send waiting for the speech said into its target, and what
  /// became of that speech's text since.
  private struct Send {
    weak var target: DictationTarget?
    let then: (_ typed: Bool) -> Void
    var typed = false
    /// Some went to the clipboard: the terminal shows another session now.
    var copied = false
  }

  /// `startDeadline`: how long the microphone may take to start before listening
  /// fails; AudioToolbox's own limit for an audio server that stopped answering.
  init(transcriber: @escaping @MainActor () -> Transcriber?,
       cleanup: @escaping @MainActor () -> DictationCleanup? = { nil },
       onDevice: @escaping @MainActor () -> DictationPreferences? = { nil },
       engine: @escaping OnDeviceDictation = { try await HexDictation.dictate($0, preferences: $1) },
       words: @escaping @MainActor () -> [String] = { [] },
       microphone: @escaping MicrophoneFactory = { MicrophoneCapture(onSamples: $0, onFailure: $1) },
       startDeadline: Duration = .seconds(9),
       spool: SpeechSpool = SpeechSpool(directory: AppDirectories.speech),
       pasteboard: UIPasteboard = .general) {
    self.transcriber = transcriber
    self.cleanup = cleanup
    self.onDevice = onDevice
    self.engine = engine
    self.words = words
    self.microphone = microphone
    self.startDeadline = startDeadline
    self.spool = spool
    self.pasteboard = pasteboard
    // Text for a terminal whose connection is lost waits, audio and all,
    // until it can take input again (or shows another session: then it is copied).
    queue.isHeld = { destination in
      MainActor.assumeIsolated {
        guard let view = destination.view, let place = destination.place, let now = view.dictationDestination else { return false }
        return place.admits(now) && !now.acceptsInput
      }
    }
    let center = NotificationCenter.default
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.stop() }
    }
    center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.retry(all: false) }
    }
    // A call, an alarm or another app taking the microphone.
    center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.stop() }
    }
    center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.stop() }
    }
  }

  /// The OpenRouter key and model from Settings › Voice; nil without a key.
  static func openRouter() -> Transcriber? {
    let (key, base) = openRouterAccess()
    guard let key else { return nil }
    return OpenRouterTranscriber(key: key, model: AppSettings.shared.voiceModel, baseURL: base)
  }

  /// Cleanup through the same OpenRouter key; nil when Settings › Voice turned it off.
  static func openRouterCleanup() -> DictationCleanup? {
    guard AppSettings.shared.cleansUpDictation else { return nil }
    let (key, base) = openRouterAccess()
    return DictationCleanup(key: key, baseURL: base)
  }

  private static func openRouterAccess() -> (key: String?, baseURL: URL) {
    #if targetEnvironment(simulator)
    // Simulator runs may pass these in the environment (SIMCTL_CHILD_…);
    // a device build has no way to send the key anywhere but OpenRouter.
    let env = ProcessInfo.processInfo.environment
    let key = env["TERM_OPENROUTER_KEY"] ?? Keychain.openRouterKey()
    let base = env["TERM_OPENROUTER_BASE_URL"].flatMap(URL.init(string:)) ?? OpenRouterTranscriber.defaultBaseURL
    #else
    let key = Keychain.openRouterKey()
    let base = OpenRouterTranscriber.defaultBaseURL
    #endif
    return (key?.isEmpty == false ? key : nil, base)
  }

  // MARK: - Listening

  /// The mic key: starts listening into `target`, or stops.
  func toggle(in target: DictationTarget) {
    if isListening { stop() } else { start(in: target) }
  }

  func start(in target: DictationTarget) {
    // A tap delivered while the app is still coming back to the front is
    // dropped: the audio session does not start for an app that isn't active.
    guard !isListening, UIApplication.shared.applicationState == .active else {
      DiagnosticLog.record(.voice, "start-declined", "reason=\(isListening ? "listening" : "inactive")")
      return
    }
    guard onDevice() != nil || transcriber() != nil else {
      DiagnosticLog.record(.voice, "start-declined", "reason=no-key")
      target.dictationNeedsSettings()
      return
    }
    // Asked of the permission system, not the audio server: a stalled audio
    // server (rpc_timeout is off) must not freeze the main thread here.
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      listen(into: target)
    case .notDetermined:
      Task { [weak self, weak target] in
        guard await AVCaptureDevice.requestAccess(for: .audio), let self, let target else { return }
        listen(into: target)
      }
    default:
      DiagnosticLog.record(.voice, "start-declined", "reason=microphone-denied")
      target.dictationNotice("Turn on Microphone for Term in the Settings app")
    }
  }

  /// Stops listening; what was said, up to the buffer the microphone was
  /// filling, is transcribed and typed.
  func stop() {
    guard let capture else { return }
    self.capture = nil
    startTimer?.cancel()
    startTimer = nil
    let run = run
    finishing[run] = Finishing(recording: recording, destination: destination, preferences: preferences, stopped: .now)
    recording = Recording()
    preferences = nil
    target = nil
    heard = HeardLevels()
    update()
    capture.stop { [weak self] in self?.recorded(run: run) }
  }

  /// A Return or Send in `target` while speech said into it is heard or on
  /// its way: listening into it stops, and `then` hears once all of that
  /// speech is out. True: it typed, and the Return or Send goes. False, with
  /// `target` told why nothing was sent: it held no speech, its text went to
  /// the clipboard (the terminal shows another session now), or a failure
  /// holds it back, leaving it queued to type when it goes through.
  /// Returns whether the key waits: false, and `then` is never called, when
  /// none of `target`'s speech can still type (none on its way, or all of it
  /// held back by a failure, so held speech never blocks what was typed).
  /// While one waits, another returns true and its `then` is never called,
  /// so the key goes once.
  func finish(_ target: DictationTarget, then: @escaping (_ typed: Bool) -> Void) -> Bool {
    let listened = self.target === target
    if listened { stop() }
    if sends.contains(where: { $0.target === target }) { return true }
    // A microphone that hands over its last buffer at once may have ended the recording already.
    guard listened || arriving(target) else { return false }
    DiagnosticLog.record(.voice, "send-waits", "listened=\(listened)")
    sends.append(Send(target: target, then: then))
    update()
    return true
  }

  /// Whether speech said into `target` is heard now or may still type: a
  /// Return or Send there waits for it (`finish`).
  func hasSpeech(for target: DictationTarget) -> Bool {
    self.target === target || arriving(target)
  }

  /// Listening `run`'s microphone handed over its last samples: the recording goes on its way.
  private func recorded(run: Int) {
    guard let finish = finishing.removeValue(forKey: run) else { return }
    let seconds = Double(finish.recording.samples.count) / Double(Recording.sampleRate)
    DiagnosticLog.record(.voice, "stopped", "run=\(run) seconds=\(DiagnosticLog.seconds(seconds))")
    var destination = finish.destination
    destination.timing = DictationTiming(stopped: finish.stopped, audioSeconds: seconds,
                                         engine: finish.preferences == nil ? "hosted" : "on-device")
    if let preferences = finish.preferences {
      destination.preferences = preferences
      dictate(finish.recording.samples, into: destination)
    } else {
      transcribe(finish.recording, into: destination)
      // The classifier goes once this recording is judged, unless a listening since uses it.
      if !isListening || self.preferences != nil { gate.release() }
    }
    update()
  }

  /// A terminal gave up the keyboard: listening into it stops with it, and
  /// a microphone failure shown on its Smart Keys goes with them.
  func targetLostFocus(_ view: DictationTarget) {
    if target === view { stop() }
    if !isListening, microphoneFailed {
      microphoneFailed = false
      update()
    }
  }

  /// Turns the microphone on into `target`. Listening shows at once; a
  /// microphone that fails, or has not started by `startDeadline`, ends it
  /// in the strip's failed state. Through OpenRouter, the transcription
  /// connection opens meanwhile, once per listening, without holding up the microphone.
  func listen(into target: DictationTarget) {
    guard !isListening else { return }
    run += 1
    let run = run
    let deadline = startDeadline
    startTimer = Task { [weak self] in
      try? await Task.sleep(for: deadline)
      guard !Task.isCancelled else { return }
      self?.microphoneStopped(run: run)
    }
    let capture = microphone({ [weak self] samples in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.heard(samples, run: run) } }
    }, { [weak self] in
      self?.microphoneStopped(run: run)
    })
    microphoneFailed = false
    DiagnosticLog.record(.voice, "listening", "run=\(run)")
    self.capture = capture
    self.target = target
    destination = Destination(view: target, place: target.dictationDestination)
    recording = Recording()
    heard = HeardLevels()
    preferences = onDevice()
    if preferences == nil {
      gate.prepare { [weak self, weak target] loaded in
        guard !loaded, let self, let target, self.target === target else { return }
        target.dictationNotice("Speech detection isn't available")
        stop()
      }
      transcriber()?.prewarm()
    }
    capture.start { [weak self] error in
      guard let self, run == self.run, isListening else { return }
      startTimer?.cancel()
      startTimer = nil
      if error != nil { microphoneStopped(run: run) }
    }
    retry(all: true)
  }

  /// The microphone of listening `run` failed, or never started.
  private func microphoneStopped(run: Int) {
    guard run == self.run, isListening else { return }
    DiagnosticLog.record(.voice, "microphone-failed", "run=\(run)")
    stop()
    microphoneFailed = true
    update()
  }

  private func heard(_ samples: [Float], run: Int) {
    guard run == self.run, isListening else {
      // The buffer the microphone was filling when listening stopped.
      _ = finishing[run]?.recording.append(samples)
      return
    }
    heard.add(recording.append(samples))
    update()
  }

  // MARK: - Transcribing

  /// A stopped recording: leveled, its silences cut, and judged by the speech
  /// classifier; with speech, its parts are queued for transcription, and
  /// without, the strip says there was no speech, at once when the
  /// recording is empty.
  private func transcribe(_ recording: Recording, into destination: Destination) {
    guard !recording.loudness.isEmpty else {
      DiagnosticLog.record(.voice, "no-speech", "reason=empty")
      record(destination.timing)
      return show(.noSpeech)
    }
    judging.append(destination)
    gate.judge(recording) { [weak self] parts in
      guard let self else { return }
      if let index = judging.firstIndex(where: { $0.view === destination.view }) { judging.remove(at: index) }
      DiagnosticLog.record(.voice, parts.isEmpty ? "no-speech" : "judged", "parts=\(parts.count)")
      if parts.isEmpty {
        record(destination.timing)
        show(.noSpeech)
      } else {
        let ids = reserve(parts: parts.count, destination, cleansUp: true)
        for (id, part) in zip(ids, parts) {
          Task.detached(priority: .userInitiated) { [weak self] in
            let audio = try? SpeechAudio.m4a(part[...])
            await self?.encoded(id, audio)
          }
        }
      }
      update()
    }
  }

  /// A recording dictated on this iPhone: its samples wait on disk as
  /// recorded and go to Hex's speech model and cleanup in turn, and its text
  /// types in order with the rest. An empty one says there was no speech at once.
  private func dictate(_ samples: [Float], into destination: Destination) {
    guard !samples.isEmpty else {
      DiagnosticLog.record(.voice, "no-speech", "reason=empty")
      record(destination.timing)
      return show(.noSpeech)
    }
    let id = reserve(parts: 1, destination, cleansUp: false)[0]
    let spool = spool
    Task.detached(priority: .userInitiated) { [weak self] in
      let file = try? spool.write(samples: samples, id: id)
      await self?.spooled(id, file)
    }
  }

  /// A spooled on-device recording to Hex's engine, after the one before
  /// it: Parakeet takes one at a time, and a second sent meanwhile would go
  /// to Apple Speech. One the engine can't turn into text keeps its place
  /// and goes again by itself, once the speech model is ready, or on a tap.
  private func dictate(_ request: TranscriptQueue<Destination>.Request) {
    let preferences = queue.entries.first { $0.id == request.id }?.target.preferences ?? onDevice() ?? DictationPreferences()
    let engine = engine
    let previous = dictating
    dictating = Task.detached(priority: .userInitiated) { [weak self] in
      await previous?.value
      let samples: [Float]
      do {
        samples = try SpeechSpool.samples(at: request.audio)
      } catch {
        await self?.failed(request.id, TranscriptionFailure(problem: .other("The recording is gone"), retriesByItself: false))
        return
      }
      do {
        let result = try await engine(samples, preferences)
        await self?.dictated(request.id, result)
      } catch {
        // Apple Speech can't run while Parakeet isn't ready (its model won't install yet).
        await self?.failed(request.id, TranscriptionFailure(problem: .other(error.localizedDescription), retriesByItself: true))
      }
    }
  }

  private func dictated(_ id: Int, _ result: DictationResult) {
    let timing = queue.entries.first { $0.id == id }?.target.timing
    timing?.engine = result.engine.rawValue
    timing?.transcribe = result.transcribeSeconds
    timing?.cleanup = result.cleanupSeconds
    timing?.tagger = result.taggerRan
    let text = DictatedText.lines(result.text)
    if text.isEmpty {
      DiagnosticLog.record(.voice, "no-speech", "reason=no-words")
      record(timing)
      show(.noSpeech)
    }
    output(queue.complete(id, dictated: text))
    sendReady()
    update()
  }

  /// Hex's speech model became ready: on-device recordings held by a failure go again.
  func engineReady() {
    retry(all: false)
  }

  private func encoded(_ id: Int, _ audio: Data?) {
    if let audio { send(audio, for: id) } else { spooled(id, nil) }
  }

  /// Holds a place in order for a recording of `parts` parts said into `target` now; returns the parts' ids.
  func reserve(parts: Int, for target: DictationTarget) -> [Int] {
    reserve(parts: parts, Destination(view: target, place: target.dictationDestination), cleansUp: true)
  }

  /// `cleansUp`: a recording sent through OpenRouter, whose text goes through `DictationCleanup`.
  private func reserve(parts: Int, _ destination: Destination, cleansUp: Bool) -> [Int] {
    watchNetwork()
    let ids = queue.reserve(parts: parts, target: destination, cleansUp: cleansUp)
    update()
    return ids
  }

  /// Spools a part's audio (m4a) to disk; it is sent once a request slot is free.
  func send(_ audio: Data, for id: Int) {
    let spool = spool
    Task.detached(priority: .userInitiated) { [weak self] in
      let file = try? spool.write(audio, id: id)
      await self?.spooled(id, file)
    }
  }

  private func spooled(_ id: Int, _ file: URL?) {
    if let file {
      queue.setAudio(file, for: id)
      sendReady()
    } else {
      output(queue.drop(id))
      cleanUp()
    }
    update()
  }

  /// Speech said before the app last quit: each file turned into text in
  /// order (on this iPhone or through OpenRouter, as it was recorded) and
  /// copied to the clipboard, never typed (where it was said is gone).
  func transcribeLeftovers() {
    let files = spool.leftovers()
    guard !files.isEmpty else { return }
    for file in files {
      let cleansUp = file.pathExtension != SpeechSpool.samples
      for id in reserve(parts: 1, Destination(view: nil, place: nil), cleansUp: cleansUp) { queue.setAudio(file, for: id) }
    }
    resend()
  }

  /// Sends spooled speech, earliest first, while a request slot is free: a
  /// recording dictated on this iPhone to Hex's engine, a part to OpenRouter.
  private func sendReady() {
    let transcriber = transcriber()
    let vocabulary = DictationWords.bounded(words())
    var requests = queue.send()
    while !requests.isEmpty {
      var freed = false
      for request in requests {
        if request.audio.pathExtension == SpeechSpool.samples {
          dictate(request)
          continue
        }
        guard let transcriber else {
          queue.fail(request.id, TranscriptionFailure(problem: .badKey, retriesByItself: false), at: .now)
          freed = true
          continue
        }
        Task { [weak self] in
          let start = ProcessInfo.processInfo.systemUptime
          do throws(TranscriptionFailure) {
            let transcript = try await transcriber.transcribe(request.audio, words: vocabulary) { [weak self] in
              Task { @MainActor in self?.waiting(request.id) }
            }
            DiagnosticLog.record(.voice, "transcribed",
              "part=\(request.id) seconds=\(DiagnosticLog.seconds(ProcessInfo.processInfo.systemUptime - start)) "
                + "characters=\(transcript.text.count) model=\(transcript.model) bytes=\(transcript.bytes) "
                + "ms=\(transcript.milliseconds) status=\(transcript.status)"
                + (transcript.provider.map { " provider=\(DiagnosticLog.name($0))" } ?? ""))
            if let timing = self?.queue.entries.first(where: { $0.id == request.id })?.target.timing {
              timing.engine = "hosted:\(transcript.model)"
              timing.transcribe += ProcessInfo.processInfo.systemUptime - start
            }
            self?.finished(request.id, transcript.text)
          } catch {
            self?.failed(request.id, error)
          }
        }
      }
      // Parts failed for want of a key free their slots for the next.
      requests = freed ? queue.send() : []
    }
  }

  private func waiting(_ id: Int) {
    queue.waiting(id)
    update()
  }

  private func finished(_ id: Int, _ text: String) {
    output(queue.complete(id, reply: text))
    cleanUp()
    sendReady()
    update()
  }

  /// Each recording whose text is all back goes through cleanup (or, with
  /// it off, straight on); its text types once every earlier one's has.
  private func cleanUp() {
    for item in queue.takeCleanups() {
      guard let cleanup = cleanup() else {
        cleaned(item, DictationCleanup.Result(text: item.text, status: .off), after: .zero)
        continue
      }
      let vocabulary = DictationWords.bounded(words())
      Task { [weak self] in
        let start = ContinuousClock.now
        let result = await cleanup.clean(item.text, vocabulary: vocabulary)
        self?.cleaned(item, result, after: ContinuousClock.now - start)
        self?.update()
      }
    }
  }

  /// Logs the outcome (never the text) and types what is now ready.
  private func cleaned(_ item: TranscriptQueue<Destination>.Cleanup, _ result: DictationCleanup.Result, after time: Duration) {
    DiagnosticLog.record(.voice, "cleanup",
      "status=\(result.status.rawValue) ms=\(Int(time / .milliseconds(1))) model=\(DictationCleanup.model) "
        + "words-in=\(DictationCleanup.words(item.text)) words-out=\(DictationCleanup.words(result.text))")
    queue.entries.first { $0.recording == item.recording }?.target.timing?.cleanup = time / .seconds(1)
    output(queue.cleaned(item.recording, text: result.text))
  }

  private func failed(_ id: Int, _ failure: TranscriptionFailure) {
    let kind = switch failure.problem {
    case .offline: "offline"
    case .badKey: "bad-key"
    case .noCredit: "no-credit"
    case .modelNotFound: "model-not-found"
    case .other: "other"
    }
    DiagnosticLog.record(.voice, "transcription-failed", "part=\(id) problem=\(kind) retries=\(failure.retriesByItself)")
    let target = queue.entries.first { $0.id == id }?.target.view
    let wasStuck = queue.problem != nil
    queue.fail(id, failure, at: .now)
    if failure.retriesByItself {
      scheduleRetry()
    } else if !wasStuck {
      // Once, for the first part held up; the strip shows the rest.
      target?.dictationNotice(Self.words(for: failure.problem))
    }
    sendReady()
    update()
  }

  /// What a target says of a problem holding its speech up.
  private static func words(for problem: VoiceProblem) -> String {
    switch problem {
    case .offline: "Offline"
    case .badKey: "OpenRouter refused the key in Settings › Voice"
    case .noCredit: "OpenRouter is out of credit"
    case .modelNotFound: "OpenRouter has no model \(AppSettings.shared.voiceModel)"
    case .other(let message): message
    }
  }

  /// Types each recording's text into its terminal while that terminal's
  /// input still goes where it went when listening started (one line unless
  /// it keeps line breaks); copies it otherwise. A Return or Send waiting
  /// for that terminal's speech learns which.
  private func output(_ ready: [TranscriptQueue<Destination>.Typed]) {
    for typed in ready {
      let send = typed.target.view.flatMap { view in sends.firstIndex { $0.target === view } }
      if let view = typed.target.view, let place = typed.target.place, place.admits(view.dictationDestination) {
        DiagnosticLog.record(.voice, "typed")
        view.typeDictation(view.dictationKeepsLineBreaks ? typed.text : DictatedText.clean(typed.text))
        if let send { sends[send].typed = true }
      } else {
        DiagnosticLog.record(.voice, "copied", "reason=\(typed.target.view == nil ? "no-terminal" : "destination-changed")")
        copy(typed.text)
        if let send { sends[send].copied = true }
      }
      record(typed.target.timing)
    }
  }

  /// Whether speech said into `target` is still on its way to text: in its
  /// microphone's last buffer, before the speech classifier, or in the queue.
  private func onItsWay(_ target: DictationTarget) -> Bool {
    finishing.values.contains { $0.destination.view === target } || judging.contains { $0.view === target }
      || queue.entries.contains { $0.target.view === target }
  }

  /// Whether speech said into `target` may still type: on its way and not
  /// held back by a failure, which keeps it queued until that clears.
  private func arriving(_ target: DictationTarget) -> Bool {
    onItsWay(target) && heldBack(target) == nil
  }

  /// What holds back the speech said into `target`, if anything does.
  private func heldBack(_ target: DictationTarget) -> VoiceProblem? {
    queue.problem(holding: { $0.view === target })
  }

  /// Ends each waiting Return or Send whose target's speech is all out, or
  /// held back by a failure, telling the target why when nothing goes.
  private func endSends() {
    for send in sends {
      guard let target = send.target else { continue }
      let why: String?
      if let problem = heldBack(target) {
        why = Self.words(for: problem)
      } else if onItsWay(target) {
        continue
      } else if send.copied {
        why = "Dictated text copied: this tab shows another session now"
      } else if !send.typed {
        why = "No speech heard"
      } else {
        why = nil
      }
      sends.removeAll { $0.target === target }
      DiagnosticLog.record(.voice, "send-ended", "sent=\(why == nil)")
      if let why { target.dictationNotice("Not sent. \(why.replacing(/[\s.]+$/, with: "")).") }
      send.then(why == nil)
    }
    // A Return or Send whose terminal or sheet is gone has no one to answer.
    sends.removeAll { $0.target == nil }
  }

  /// A recording's one log line, as its text goes out or none was heard
  /// (never the text): from the stop tap to then, and where the time went.
  private func record(_ timing: DictationTiming?) {
    guard let timing else { return }
    let s = DiagnosticLog.seconds
    DiagnosticLog.record(.voice, "dictation",
      "engine=\(timing.engine) audio_s=\(s(timing.audioSeconds)) stop_to_text_s=\(s((.now - timing.stopped) / .seconds(1))) "
        + "transcribe_s=\(s(timing.transcribe)) cleanup_s=\(s(timing.cleanup)) tagger=\(timing.tagger ? 1 : 0)")
  }

  private func copy(_ text: String) {
    let joined = copied.flatMap { $0.changeCount == pasteboard.changeCount ? $0.text + " " + text : nil } ?? text
    pasteboard.string = joined
    copied = (joined, pasteboard.changeCount)
    show(.copied)
  }

  /// Shows `note` in the strip for 3 seconds, and says it to VoiceOver.
  private func show(_ note: VoiceNote) {
    self.note = note
    UIAccessibility.post(notification: .announcement, argument: note == .copied ? "Dictated text copied" : "No speech heard")
    noteTimer?.cancel()
    noteTimer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled else { return }
      self?.note = nil
    }
  }

  // MARK: - Retrying

  /// The strip's tap: everything queued goes again, each schedule from the start.
  func retry() {
    retry(all: true)
  }

  /// Forgets everything queued.
  func discard() {
    queue.discard()
    scheduleRetry()
    update()
  }

  /// The network came back (tests call this in place of the path monitor).
  func networkReturned() {
    queue.connected()
    retry(all: false)
  }

  private func retry(all: Bool) {
    queue.retry(all: all)
    resend()
  }

  private func resend() {
    output(queue.release())
    cleanUp()
    sendReady()
    scheduleRetry()
    update()
  }

  /// Wakes at the earliest failed part's own time to go again.
  private func scheduleRetry() {
    retryTimer?.cancel()
    retryTimer = nil
    guard let at = queue.nextRetry else { return }
    retryTimer = Task { [weak self] in
      try? await Task.sleep(until: at, clock: .continuous)
      guard !Task.isCancelled, let self else { return }
      retryTimer = nil
      queue.retryDue(at: .now)
      resend()
    }
  }

  private func watchNetwork() {
    guard path == nil else { return }
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      guard path.status == .satisfied else { return }
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.networkReturned() } }
    }
    monitor.start(queue: .main)
    path = monitor
  }

  // MARK: - State

  private func update() {
    for file in queue.takeReleasedAudio() { spool.remove(file) }
    if queue.isHolding, holdTimer == nil {
      holdTimer = Task { [weak self] in
        try? await Task.sleep(for: .seconds(1))
        guard let self else { return }
        holdTimer = nil
        output(queue.release())
        cleanUp()
        update()
      }
    }
    // Stopped recordings not in the queue yet: the last buffer or the classifier is still to come.
    let arriving = judging.count + finishing.count
    let busy = !queue.isEmpty || arriving > 0
    if isListening {
      state = .listening(heard)
    } else if let problem = queue.problem {
      state = .failed(queued: queue.count, problem: problem)
    } else if microphoneFailed {
      state = .microphoneUnavailable
    } else if busy, arriving == 0, queue.cleaningCount == queue.count {
      state = .cleaningUp(pending: queue.count)
    } else if busy {
      state = .transcribing(pending: queue.count + arriving)
    } else {
      state = .idle
    }
    // Recordings still on their way finish after the app leaves the screen.
    if !busy, backgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    } else if busy, backgroundTask == .invalid {
      backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Transcribe speech") { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          UIApplication.shared.endBackgroundTask(self.backgroundTask)
          self.backgroundTask = .invalid
        }
      }
    }
    endSends()
  }
}

/// A recording's way from the stop tap to its text, for its one log line.
@MainActor
final class DictationTiming {
  let stopped: ContinuousClock.Instant
  let audioSeconds: Double
  /// `parakeetV2`, `appleSpeech` or `hosted:<model>`.
  var engine: String
  /// The speech model's seconds (OpenRouter: its requests', added up).
  var transcribe = 0.0
  var cleanup = 0.0
  /// Hex's cleanup tagger ran.
  var tagger = false

  init(stopped: ContinuousClock.Instant, audioSeconds: Double, engine: String) {
    self.stopped = stopped
    self.audioSeconds = audioSeconds
    self.engine = engine
  }
}
