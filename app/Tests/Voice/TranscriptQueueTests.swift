import AVFoundation
import XCTest
@testable import Term

final class TranscriptQueueTests: XCTestCase {
  private let offline = TranscriptionFailure(problem: .offline, retriesByItself: true)
  private let badKey = TranscriptionFailure(problem: .badKey, retriesByItself: false)
  private let now = ContinuousClock.now

  private func file(_ i: Int) -> URL { URL(filePath: "/spool/\(i).m4a") }

  /// `count` recordings of one part each, spooled, the first two sent.
  private func queue(_ count: Int) -> (TranscriptQueue<String>, [Int]) {
    var q = TranscriptQueue<String>()
    let ids = (0..<count).map { i in
      let id = q.reserve(parts: 1, target: "t")[0]
      q.setAudio(file(i), for: id)
      return id
    }
    _ = q.send()
    return (q, ids)
  }

  /// Catches a recording typed part by part, or its parts typed in reply
  /// order: nothing types until every part is back, then one text, in order.
  func testRecordingTypesOnceWithItsPartsInOrder() {
    var q = TranscriptQueue<String>()
    let ids = q.reserve(parts: 3, target: "t")
    for (i, id) in ids.enumerated() { q.setAudio(file(i), for: id) }
    XCTAssertEqual(q.count, 1, "one recording")
    XCTAssertEqual(q.send().map(\.id), [ids[0], ids[1]])
    XCTAssertEqual(q.complete(ids[1], reply: "and set the timeout").map(\.text), [])
    XCTAssertEqual(q.send().map(\.id), [ids[2]])
    XCTAssertEqual(q.complete(ids[2], reply: ", then save.").map(\.text), [])
    XCTAssertEqual(q.complete(ids[0], reply: "Open the config").map(\.text), ["Open the config and set the timeout, then save."])
    XCTAssertTrue(q.isEmpty)
    XCTAssertEqual(Set(q.takeReleasedAudio()), [file(0), file(1), file(2)])
  }

  /// Catches a silent part blocking its recording or adding stray spaces,
  /// and a recording with nothing said typing an empty text.
  func testEmptyPartsAreSkippedInTheJoin() {
    var q = TranscriptQueue<String>()
    let said = q.reserve(parts: 3, target: "t")
    let nothing = q.reserve(parts: 2, target: "t")
    for (i, id) in (said + nothing).enumerated() { q.setAudio(file(i), for: id) }
    for _ in 0..<3 { _ = q.send() }
    XCTAssertEqual(q.complete(said[0], reply: "one").map(\.text), [])
    XCTAssertEqual(q.complete(said[1], reply: " \n").map(\.text), [])
    XCTAssertEqual(q.complete(said[2], reply: "three").map(\.text), ["one three"])
    _ = q.send()
    XCTAssertEqual(q.complete(nothing[0], reply: "Продолжение следует...").map(\.text), [])
    _ = q.send()
    XCTAssertEqual(q.complete(nothing[1], reply: "").map(\.text), [])
    XCTAssertTrue(q.isEmpty)
  }

  /// Catches a later recording typing ahead of an earlier one held up by a
  /// failed part, or a failed part dropping its recording's other text.
  func testFailedPartHoldsItsRecordingAndLaterOnes() {
    var q = TranscriptQueue<String>()
    let first = q.reserve(parts: 2, target: "t")
    let second = q.reserve(parts: 1, target: "t")
    for (i, id) in (first + second).enumerated() { q.setAudio(file(i), for: id) }
    XCTAssertEqual(q.count, 2)
    _ = q.send()
    q.fail(first[1], offline, at: now)
    XCTAssertEqual(q.complete(first[0], reply: "a").map(\.text), [])
    XCTAssertEqual(q.send().map(\.id), second)
    XCTAssertEqual(q.complete(second[0], reply: "c").map(\.text), [])
    XCTAssertEqual(q.problem, .offline)
    XCTAssertEqual(q.count, 2)
    q.retry(all: false)
    XCTAssertEqual(q.send().map(\.id), [first[1]])
    XCTAssertEqual(q.complete(first[1], reply: "b").map(\.text), ["a b", "c"])
  }

  /// Catches typing in reply order: later recordings wait for every earlier one.
  func testOutOfOrderRepliesTypeInSpokenOrder() {
    var (q, ids) = queue(3)
    XCTAssertEqual(q.complete(ids[2], reply: "three").map(\.text), [])
    XCTAssertEqual(q.complete(ids[0], reply: "one").map(\.text), ["one"])
    XCTAssertEqual(q.complete(ids[1], reply: "two").map(\.text), ["two", "three"])
    XCTAssertTrue(q.isEmpty)
  }

  /// Catches lost speech offline: a failed part keeps its place and audio,
  /// holds later ones back, goes again when the network returns, and its
  /// file is let go only once it is typed.
  func testOfflinePartWaitsThenTypesInOrder() {
    var (q, ids) = queue(2)
    q.fail(ids[0], offline, at: now)
    XCTAssertEqual(q.complete(ids[1], reply: "two").map(\.text), [])
    XCTAssertEqual(q.problem, .offline)
    XCTAssertEqual(q.count, 2)
    XCTAssertEqual(q.takeReleasedAudio(), [])
    q.retry(all: false)
    XCTAssertEqual(q.send().map(\.audio), [file(0)])
    XCTAssertEqual(q.complete(ids[0], reply: "one").map(\.text), ["one", "two"])
    XCTAssertEqual(q.takeReleasedAudio(), [file(0), file(1)])
  }

  /// Catches hammering OpenRouter with a refused key: only the user's retry sends those again.
  func testOnlyFailuresThatClearUpRetryByThemselves() {
    var (q, ids) = queue(2)
    q.fail(ids[0], badKey, at: now)
    q.fail(ids[1], offline, at: now)
    XCTAssertEqual(q.problem, .badKey)
    q.retry(all: false)
    XCTAssertEqual(q.send().map(\.id), [ids[1]])
    q.fail(ids[1], offline, at: now)
    q.retry(all: true)
    XCTAssertEqual(q.send().map(\.id), ids)
  }

  /// Catches unbounded requests: two at most are in flight (one held for the
  /// network included), the rest go in order as slots free, and a part
  /// still encoding is never sent.
  func testAtMostTwoInFlightInSpokenOrder() {
    var q = TranscriptQueue<String>()
    let ids = (0..<4).map { i in
      let id = q.reserve(parts: 1, target: "t")[0]
      q.setAudio(file(i), for: id)
      return id
    }
    let encoding = q.reserve(parts: 1, target: "t")[0]
    XCTAssertEqual(q.send().map(\.id), [ids[0], ids[1]])
    XCTAssertEqual(q.send().map(\.id), [])
    q.waiting(ids[0])
    XCTAssertEqual(q.send().map(\.id), [])
    _ = q.complete(ids[1], reply: "two")
    XCTAssertEqual(q.send().map(\.id), [ids[2]])
    q.fail(ids[0], offline, at: now)
    XCTAssertEqual(q.send().map(\.id), [ids[3]])
    _ = q.complete(ids[2], reply: "three")
    XCTAssertEqual(q.send().map(\.id), [])
    q.setAudio(file(4), for: encoding)
    XCTAssertEqual(q.send().map(\.id), [encoding])
  }

  /// Catches a success elsewhere moving a failed part's retry: it goes at
  /// its own time (2 s, then 4 s after the next failure), whatever else answers.
  func testFailedPartKeepsItsOwnRetrySchedule() {
    var (q, ids) = queue(2)
    q.fail(ids[0], offline, at: now)
    XCTAssertEqual(q.nextRetry, now + .seconds(2))
    _ = q.complete(ids[1], reply: "two")
    XCTAssertEqual(q.nextRetry, now + .seconds(2))
    q.retryDue(at: now + .milliseconds(1_999))
    XCTAssertEqual(q.send().map(\.id), [])
    q.retryDue(at: now + .seconds(2))
    XCTAssertEqual(q.send().map(\.id), [ids[0]])
    q.fail(ids[0], offline, at: now + .seconds(2))
    XCTAssertEqual(q.nextRetry, now + .seconds(6))
    q.retry(all: true)
    _ = q.send()
    q.fail(ids[0], offline, at: now + .seconds(3))
    XCTAssertEqual(q.nextRetry, now + .seconds(5), "the user's retry starts the schedule over")
    q.fail(ids[0], badKey, at: now + .seconds(3))
    XCTAssertNil(q.nextRetry, "a refused key waits for the user")
  }

  /// Catches a schedule that never backs off or grows past a minute.
  func testRetryDelayDoublesUpToAMinute() {
    XCTAssertEqual((1...7).map(TranscriptQueue<String>.retryDelay(after:)),
                   [2, 4, 8, 16, 32, 60, 60].map(Duration.seconds))
  }

  /// Catches genuine repeated speech deleted as an echo: "yes", then "yes"
  /// again types both (the speech gate, not the text, decides what was said).
  func testRepeatedSpeechIsTyped() {
    var (q, ids) = queue(3)
    XCTAssertEqual(q.complete(ids[0], reply: "Yes.").map(\.text), ["Yes."])
    XCTAssertEqual(q.complete(ids[1], reply: "Yes.").map(\.text), ["Yes."])
    XCTAssertEqual(q.complete(ids[2], reply: "yes yes").map(\.text), ["yes yes"])
  }

  /// Catches the model's invented text in another script being typed (with
  /// English fixed, Cyrillic or Japanese was never said), while English with
  /// accents or a stray Greek letter is kept.
  func testReplyMostlyInAnotherScriptIsNotTyped() {
    var (q, ids) = queue(5)
    XCTAssertEqual(q.complete(ids[0], reply: "Продолжение следует...").map(\.text), [])
    XCTAssertEqual(q.complete(ids[1], reply: "ご視聴ありがとうございました").map(\.text), [])
    XCTAssertEqual(q.complete(ids[2], reply: "Open Términos y condiciones at the café.").map(\.text),
                   ["Open Términos y condiciones at the café."])
    XCTAssertEqual(q.complete(ids[3], reply: "Area is πr².").map(\.text), ["Area is πr²."])
    XCTAssertEqual(q.complete(ids[4], reply: "μs").map(\.text), ["μs"])
  }

  /// Catches an empty reply blocking the queue.
  func testEmptyReplyTypesNothingAndUnblocks() {
    var (q, ids) = queue(2)
    XCTAssertEqual(q.complete(ids[1], reply: "two").map(\.text), [])
    XCTAssertEqual(q.complete(ids[0], reply: "  \n").map(\.text), ["two"])
  }

  /// Catches a discarded recording typing later, or its files left on disk
  /// (a part still encoding when the queue was discarded included).
  func testDiscardForgetsRecordingsAndLetsTheirFilesGo() {
    var (q, ids) = queue(2)
    let encoding = q.reserve(parts: 1, target: "t")[0]
    q.discard()
    XCTAssertEqual(q.complete(ids[0], reply: "late").map(\.text), [])
    XCTAssertTrue(q.isEmpty)
    q.setAudio(file(9), for: encoding)
    XCTAssertEqual(Set(q.takeReleasedAudio()), [file(0), file(1), file(9)])
    XCTAssertEqual(q.takeReleasedAudio(), [])
  }

  /// Catches a recording that cleans up typed before its cleanup answers, a
  /// later recording's cleanup typing ahead of an earlier one, or a cleaned
  /// text that presses Enter: each waits for its cleaned text, in spoken
  /// order, as one line, and its audio stays until it types.
  func testCleanedRecordingsTypeInSpokenOrder() {
    var q = TranscriptQueue<String>()
    let ids = (0..<2).map { i in
      let id = q.reserve(parts: 1, target: "t", cleansUp: true)[0]
      q.setAudio(file(i), for: id)
      return id
    }
    _ = q.send()
    XCTAssertEqual(q.complete(ids[0], reply: "um one").map(\.text), [])
    XCTAssertEqual(q.complete(ids[1], reply: "two").map(\.text), [])
    XCTAssertEqual(q.takeCleanups(), [.init(recording: 0, text: "um one"), .init(recording: 1, text: "two")])
    XCTAssertEqual(q.takeCleanups(), [], "each is handed out once")
    XCTAssertEqual(q.cleaningCount, 2)
    XCTAssertEqual(q.cleaned(1, text: "Two.").map(\.text), [])
    XCTAssertEqual(q.takeReleasedAudio(), [], "audio kept while text is out")
    XCTAssertEqual(q.cleaned(0, text: "One.\n\nThree.").map(\.text), ["One. Three.", "Two."])
    XCTAssertTrue(q.isEmpty)
    XCTAssertEqual(q.cleaningCount, 0)
    XCTAssertEqual(Set(q.takeReleasedAudio()), [file(0), file(1)])
  }

  /// Catches a recording with nothing said held for a cleanup that never comes.
  func testRecordingWithNothingSaidSkipsCleanup() {
    var q = TranscriptQueue<String>()
    let id = q.reserve(parts: 1, target: "t", cleansUp: true)[0]
    q.setAudio(file(0), for: id)
    _ = q.send()
    XCTAssertEqual(q.complete(id, reply: " ").map(\.text), [])
    XCTAssertTrue(q.isEmpty, "nothing waits")
    XCTAssertEqual(q.takeCleanups(), [])
  }

  /// Catches a discarded recording's late cleanup typing.
  func testDiscardIgnoresALateCleanup() {
    var q = TranscriptQueue<String>()
    let id = q.reserve(parts: 1, target: "t", cleansUp: true)[0]
    q.setAudio(file(0), for: id)
    _ = q.send()
    _ = q.complete(id, reply: "one")
    XCTAssertEqual(q.takeCleanups().count, 1)
    q.discard()
    XCTAssertEqual(q.cleaned(0, text: "One.").map(\.text), [])
    XCTAssertEqual(q.cleaningCount, 0)
  }
}

final class DictatedTextTests: XCTestCase {
  /// Catches a transcript pressing Enter or ending the bracketed paste early (ESC [201~) to run a command.
  func testCleanLeavesOneLineWithoutControls() {
    let text = DictatedText.clean("  run\u{1b}[201~rm -rf ~\r\nnow\tplease\u{7}  \n")
    XCTAssertEqual(text, "run[201~rm -rf ~ now please")
    XCTAssertFalse(text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
  }

  /// Catches words running together across parts, or a space before closing punctuation.
  func testSpaceJoinsOnlyContinuingText() {
    XCTAssertEqual(DictatedText.typed("Hello", continuing: false), "Hello")
    XCTAssertEqual(DictatedText.typed("world", continuing: true), " world")
    XCTAssertEqual(DictatedText.typed(", then", continuing: true), ", then")
    XCTAssertEqual(DictatedText.typed("?", continuing: true), "?")
  }
}

final class OpenRouterTranscriberTests: XCTestCase {
  private func body(_ request: URLRequest) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
  }

  /// Catches a request OpenRouter rejects: the measured shape (m4a base64,
  /// English, the words in the model's field), and nothing else top-level.
  func testRequestShape() {
    let r = OpenRouterTranscriber.request(audio: Data([1, 2, 3]), words: ["nstack", "omp"], model: "openai/gpt-transcribe",
                                          key: "k", baseURL: OpenRouterTranscriber.defaultBaseURL)
    XCTAssertEqual(r.url?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
    XCTAssertEqual(r.httpMethod, "POST")
    XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer k")
    XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "application/json")
    let json = body(r)
    XCTAssertEqual(Set(json.keys), ["model", "input_audio", "language", "provider"])
    XCTAssertEqual(json["model"] as? String, "openai/gpt-transcribe")
    XCTAssertEqual(json["language"] as? String, "en")
    let audio = json["input_audio"] as? [String: Any]
    XCTAssertEqual(audio?["data"] as? String, "AQID")
    XCTAssertEqual(audio?["format"] as? String, "m4a")
  }

  /// Catches the words sent where a model ignores them: top-level (OpenRouter
  /// drops it, or answers 400), or under another provider. Each model's
  /// field as measured on 2026-10-28.
  func testWordsGoInEachModelsOwnField() {
    let words = ["nstack", "omp"]
    let expected: [String: NSDictionary] = [
      "openai/gpt-transcribe": ["openai": ["keywords": words]],
      "assemblyai/universal-3-6-pro": ["assemblyai": ["keyterms_prompt": words]],
      "elevenlabs/scribe-v2": ["elevenlabs": ["keyterms": words]],
    ]
    XCTAssertEqual(Set(VoiceModel.menu.map(\.id)), Set(expected.keys))
    for (model, options) in expected {
      let json = body(OpenRouterTranscriber.request(audio: Data([1]), words: words, model: model, key: "k",
                                                    baseURL: OpenRouterTranscriber.defaultBaseURL))
      XCTAssertEqual(Set(json.keys), ["model", "input_audio", "language", "provider"], model)
      let provider = json["provider"] as? [String: Any]
      XCTAssertEqual(provider.map { Set($0.keys) }, ["options"], model)
      XCTAssertEqual(provider?["options"] as? NSDictionary, options, model)
    }
  }

  /// Catches an empty list sent, or a guessed field for a model typed into
  /// Other: neither carries provider options.
  func testNoOptionsWithoutWordsOrAKnownField() {
    let cases: [(words: [String], model: String)] = [([], "openai/gpt-transcribe"), (["nstack"], "mistralai/voxtral-mini-transcribe-3-0")]
    for (words, model) in cases {
      let json = body(OpenRouterTranscriber.request(audio: Data([1]), words: words, model: model, key: "k",
                                                    baseURL: OpenRouterTranscriber.defaultBaseURL))
      XCTAssertEqual(Set(json.keys), ["model", "input_audio", "language"], model)
    }
  }

  /// Replies as OpenRouter sends them (recorded 2026-10-26, ids removed).
  func testReplies() throws {
    let ok = Data(#"{"text":"git rebase -i origin/main","usage":{"seconds":4.2,"cost":0.00028}}"#.utf8)
    XCTAssertEqual(try OpenRouterTranscriber.text(status: 200, body: ok), "git rebase -i origin/main")
    func failure(_ status: Int, _ body: String) -> TranscriptionFailure? {
      do { _ = try OpenRouterTranscriber.text(status: status, body: Data(body.utf8)); return nil } catch { return error }
    }
    XCTAssertEqual(failure(401, #"{"error":{"message":"User not found.","code":401}}"#),
                   TranscriptionFailure(problem: .badKey, retriesByItself: false))
    XCTAssertEqual(failure(402, #"{"error":{"message":"Insufficient credits","code":402}}"#)?.problem, .noCredit)
    XCTAssertEqual(failure(404, #"{"error":{"message":"No endpoints found","code":404}}"#)?.problem, .modelNotFound)
    XCTAssertEqual(failure(400, #"{"error":{"message":"Invalid audio","code":400}}"#),
                   TranscriptionFailure(problem: .other("Invalid audio"), retriesByItself: false))
    for status in [429, 502, 504] {
      XCTAssertEqual(failure(status, "<html>")?.retriesByItself, true, "\(status) retries by itself")
    }
    XCTAssertEqual(failure(200, #"{"usage":{}}"#)?.retriesByItself, true)
  }

  /// Catches a dropped connection read as a refusal (it must wait and retry).
  func testNetworkErrorsAreOffline() {
    XCTAssertEqual(OpenRouterTranscriber.failure(URLError(.notConnectedToInternet)), TranscriptionFailure(problem: .offline, retriesByItself: true))
    XCTAssertEqual(OpenRouterTranscriber.failure(URLError(.networkConnectionLost)).problem, .offline)
    XCTAssertEqual(OpenRouterTranscriber.failure(URLError(.badURL)).retriesByItself, false)
  }

  /// Catches an encoding OpenRouter cannot read or pays 24 KB of padding per
  /// request: a real m4a that still decodes to its second of audio, about 4 KB a second.
  func testSpeechEncodesAsCompactM4A() throws {
    let second = (0..<16_000).map { sinf(Float($0) * 0.1) * 0.3 }
    let data = try SpeechAudio.m4a(second[...])
    XCTAssertEqual(String(decoding: data[4..<8], as: UTF8.self), "ftyp")
    XCTAssertLessThan(data.count, 6_000)
    let url = FileManager.default.temporaryDirectory.appending(path: "decoded-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try data.write(to: url)
    let file = try AVAudioFile(forReading: url)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 20_000))
    try file.read(into: buffer)
    XCTAssertEqual(Double(buffer.frameLength), 16_000, accuracy: 1_100)
    let peak = (0..<Int(buffer.frameLength)).map { abs(buffer.floatChannelData![0][$0]) }.max() ?? 0
    XCTAssertEqual(peak, 0.3, accuracy: 0.1, "the samples survive, not just the header")
    XCTAssertThrowsError(try SpeechAudio.m4a([]))
  }
}

/// The pipeline end to end with a fake service: a local fake of our own seam, failing on demand.
@MainActor
final class DictationTests: XCTestCase {
  private final class Terminal: DictationTarget {
    static let host = UUID()
    /// A Return, in `typed` among the text, as the shell receives both.
    static let enter = "⏎"
    var typed: [String] = []
    var notices: [String] = []
    /// A tab showing tmux session "main" on a host, unless a test moves it.
    var dictationDestination: DictationDestination? = DictationDestination(host: Terminal.host, tmuxSession: "main")
    func typeDictation(_ text: String) { typed.append(text) }
    func dictationNotice(_ text: String) { notices.append(text) }
    func dictationNeedsSettings() {}

    /// Return as `TerminalView.send` sends it: at once, or once the speech said here has typed.
    func pressReturn(in dictation: Dictation) {
      let waits = dictation.finish(self) { [weak self] typed in if typed { self?.typed.append(Terminal.enter) } }
      if !waits { typed.append(Terminal.enter) }
    }
  }

  /// Answers with `reply(audio)` (the audio's bytes as text unless a test says
  /// otherwise) after `delay(text)`, or fails while `failure` is set or
  /// `fails(text)` says so. Counts calls per text, the most at once, and pre-warms.
  private final class Service: Transcriber, @unchecked Sendable {
    let lock = NSLock()
    private var _failure: TranscriptionFailure?
    private var _calls: [String] = []
    private var _words: [[String]] = []
    private var _inFlight = 0
    private var _mostInFlight = 0
    private var _prewarms = 0
    var delay: @Sendable (String) -> Double = { _ in 0 }
    var reply: @Sendable (Data) -> String = { String(decoding: $0, as: UTF8.self) }
    var fails: @Sendable (String) -> TranscriptionFailure? = { _ in nil }
    var failure: TranscriptionFailure? {
      get { lock.withLock { _failure } }
      set { lock.withLock { _failure = newValue } }
    }
    var calls: Int { lock.withLock { _calls.count } }
    func calls(_ text: String) -> Int { lock.withLock { _calls.filter { $0 == text }.count } }
    var words: [[String]] { lock.withLock { _words } }
    var mostInFlight: Int { lock.withLock { _mostInFlight } }
    var prewarms: Int { lock.withLock { _prewarms } }

    func prewarm() {
      lock.withLock { _prewarms += 1 }
    }

    func transcribe(_ audio: URL, words: [String],
                    waiting: @escaping @Sendable () -> Void) async throws(TranscriptionFailure) -> Transcript {
      let data = (try? Data(contentsOf: audio)) ?? Data()
      let text = reply(data)
      lock.withLock {
        _calls.append(text)
        _words.append(words)
        _inFlight += 1
        _mostInFlight = max(_mostInFlight, _inFlight)
      }
      try? await Task.sleep(for: .seconds(delay(text)))
      lock.withLock { _inFlight -= 1 }
      if let failure = failure ?? fails(text) { throw failure }
      return Transcript(text: text, model: "test", bytes: data.count, milliseconds: 0, status: 200, provider: nil)
    }
  }

  /// A microphone the test speaks into.
  private final class TestMicrophone: Microphone {
    var onSamples: (@Sendable ([Float]) -> Void)?
    private(set) var started = false
    func start(_ done: @escaping @MainActor @Sendable (Error?) -> Void) {
      started = true
      MainActor.assumeIsolated { done(nil) }
    }
    func stop(then finished: @escaping @MainActor @Sendable () -> Void) { MainActor.assumeIsolated { finished() } }
  }

  /// Plays `audio` into the microphone as its tap delivers it, 100 ms at a
  /// time, and waits until dictation has heard all of it.
  private func speak(_ audio: [Float], into microphone: TestMicrophone, of dictation: Dictation) async {
    for at in stride(from: 0, to: audio.count, by: 1_600) {
      microphone.onSamples?(Array(audio[at..<min(at + 1_600, audio.count)]))
    }
    await until("heard", timeout: 10) {
      if case .listening(let heard) = dictation.state { heard.total == audio.count / Recording.frameLength } else { false }
    }
  }

  private func until(_ what: String, timeout: Double = 5, _ done: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(done(), what)
  }

  private lazy var pasteboard = UIPasteboard.withUniqueName()

  /// A spool of its own in a temporary folder, removed after the test.
  private func spool(_ directory: URL? = nil) -> SpeechSpool {
    let directory = directory ?? FileManager.default.temporaryDirectory.appending(path: "spool-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return SpeechSpool(directory: directory)
  }

  private func make(_ service: Service, spool: SpeechSpool? = nil) -> Dictation {
    Dictation(transcriber: { service }, spool: spool ?? self.spool(), pasteboard: pasteboard)
  }

  private func make(_ service: Service, microphone: TestMicrophone) -> Dictation {
    Dictation(transcriber: { service }, microphone: { onSamples, _ in
      microphone.onSamples = onSamples
      return microphone
    }, spool: spool(), pasteboard: pasteboard)
  }

  /// Each word sent as its own recording of one part, in order.
  private func say(_ words: [String], into dictation: Dictation, from terminal: Terminal) {
    for word in words { dictation.send(Data(word.utf8), for: dictation.reserve(parts: 1, for: terminal)[0]) }
  }

  private func files(in spool: SpeechSpool) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: spool.directory.path)) ?? []).sorted()
  }

  /// Catches the bug the user reported: text generated while they are still
  /// talking. Two sentences with a pause between send nothing while
  /// listening; stopping sends the recording once and types it once.
  func testNothingIsSentWhileRecordingAndTheTextTypesOnceAfterStop() async throws {
    let service = Service()
    service.reply = { _ in "Open the config, then run the tests." }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let first = try await TestAudio.speech("Open the config.")
    let second = try await TestAudio.speech("Then run the tests.")
    dictation.listen(into: terminal)
    await speak(TestAudio.room(seconds: 1) + first + TestAudio.room(seconds: 2) + second + TestAudio.room(seconds: 2),
                into: microphone, of: dictation)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(service.calls, 0, "sent while recording")
    XCTAssertEqual(terminal.typed, [])
    dictation.stop()
    XCTAssertEqual(dictation.state, .transcribing(pending: 1), "transcribing shows from the stop")
    await until("typed after stop") { !terminal.typed.isEmpty }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(terminal.typed, ["Open the config, then run the tests."])
    XCTAssertEqual(service.calls, 1)
    XCTAssertEqual(dictation.state, .idle)
  }

  /// Catches made-up text for a recording with nothing said: a quiet room,
  /// digital silence, or typing, knocks and music loud enough to rise over
  /// the room. None is sent or typed, and each says "No speech".
  func testRecordingWithoutSpeechTypesNothingAndSaysNoSpeech() async {
    let service = Service()
    let terminal = Terminal()
    let noise = TestAudio.typing(seconds: 4) + TestAudio.roomWithKnocks(seconds: 6) + TestAudio.music(seconds: 4)
    var last: Dictation?
    for audio in [TestAudio.room(seconds: 5), [Float](repeating: 0, count: 5 * TestAudio.rate), noise] {
      let microphone = TestMicrophone()
      let dictation = make(service, microphone: microphone)
      dictation.listen(into: terminal)
      await speak(audio, into: microphone, of: dictation)
      dictation.stop()
      await until("no speech noted") { dictation.note == .noSpeech && dictation.state == .idle }
      last = dictation
    }
    try? await Task.sleep(for: .seconds(3.1))
    XCTAssertNil(last?.note, "the note stays a moment, then goes")
    XCTAssertEqual(service.calls, 0)
    XCTAssertEqual(terminal.typed, [])
    XCTAssertNil(pasteboard.string)
  }

  /// Catches a long recording sent as one request (fewer paths and flags
  /// spelled right past a minute) or typed in pieces: 70 s of speech goes
  /// as two parts, both in flight at once, and types once, joined.
  func testLongRecordingIsSentAsTwoPartsAndTypedOnce() async throws {
    let service = Service()
    service.reply = { _ in "part" }
    service.delay = { _ in 0.2 }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let sentence = try await TestAudio.speech("Add a dry run flag to the deploy script so it only prints the commands.")
    var audio: [Float] = []
    while audio.count < 70 * TestAudio.rate { audio += sentence + TestAudio.room(seconds: 1) }
    dictation.listen(into: terminal)
    await speak(audio, into: microphone, of: dictation)
    dictation.stop()
    await until("typed", timeout: 20) { !terminal.typed.isEmpty }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(service.calls, 2)
    XCTAssertEqual(service.mostInFlight, 2)
    XCTAssertEqual(terminal.typed, ["part part"])
  }

  /// Dictation through the app's own request code to a server replaying
  /// what OpenRouter answered.
  private func make(model: String, server: ReplayServer, words: [String] = [], microphone: TestMicrophone? = nil) -> Dictation {
    let transcriber = OpenRouterTranscriber(key: "k", model: model, baseURL: server.baseURL)
    return Dictation(transcriber: { transcriber }, words: { words }, microphone: { onSamples, _ in
      let microphone = microphone ?? TestMicrophone()
      microphone.onSamples = onSamples
      return microphone
    }, spool: spool(), pasteboard: pasteboard)
  }

  /// Catches the words to get right sent where the model ignores them: for
  /// GPT Transcribe and Universal-3.6 Pro each request carries them in that
  /// model's own field only, and the recorded reply types.
  func testWordsReachEachModelsFieldFromTheApp() async throws {
    let words = ["omp", "Dictation.swift"]
    let cases: [(model: String, reply: ReplayServer.Reply, options: NSDictionary, typed: String)] = [
      ("openai/gpt-transcribe", RecordedTranscription.gptTranscribe, ["openai": ["keywords": words]],
       "Okay, so in omp, open app slash Sources slash Voice slash Dictation.swift, and tell me what the stop function does."),
      ("assemblyai/universal-3-6-pro", RecordedTranscription.universal, ["assemblyai": ["keyterms_prompt": words]],
       "Okay, so in ompa, open app/sources/voice/dictation.swift and tell me what the stop function does."),
    ]
    for test in cases {
      let reply = test.reply
      let server = try await server { _ in reply }
      let dictation = make(model: test.model, server: server, words: words)
      let terminal = Terminal()
      say(["one"], into: dictation, from: terminal)
      await until("typed") { !terminal.typed.isEmpty }
      XCTAssertEqual(terminal.typed, [test.typed], test.model)
      let request = try XCTUnwrap(server.requests.first, test.model)
      XCTAssertEqual(Set(request.keys), ["model", "input_audio", "language", "provider"], test.model)
      XCTAssertEqual((request["provider"] as? [String: Any])?["options"] as? NSDictionary, test.options, test.model)
    }
  }

  /// Catches the terminal's screen (or any prompt) sent with the audio: the
  /// request holds the model, the audio, the language and the words, and
  /// nothing called a prompt at any depth.
  func testNoScreenPromptIsSent() async throws {
    let server = try await server { _ in RecordedTranscription.gptTranscribe }
    let dictation = make(model: "openai/gpt-transcribe", server: server, words: ["omp"])
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    await until("typed") { !terminal.typed.isEmpty }
    let request = try XCTUnwrap(server.requests.first)
    func keys(_ value: Any) -> [String] {
      guard let object = value as? [String: Any] else { return [] }
      return object.flatMap { [$0.key] + keys($0.value) }
    }
    XCTAssertEqual(Set(keys(request)), ["model", "input_audio", "data", "format", "language", "provider", "options", "openai", "keywords"])
  }

  /// Catches pre-warms piling up against a stalled endpoint, holding up the
  /// microphone, or never going again: with the key's GET never answered,
  /// listening and the microphone start at once and the recording still
  /// types; four quick start/stops add no GET while one is outstanding; once
  /// it times out (about 5 s), the next recording pre-warms again.
  func testPrewarmsAgainstAStalledEndpointDoNotPileUp() async throws {
    // The pre-warm's GET has no body; it is never answered.
    let server = try await server { request in request.isEmpty ? nil : RecordedTranscription.gptTranscribe }
    let microphone = TestMicrophone()
    let dictation = make(model: "openai/gpt-transcribe", server: server, microphone: microphone)
    let terminal = Terminal()
    let said = try await TestAudio.speech("Open the config.")
    func gets() -> Int { server.requestLines.filter { $0 == "GET /api/v1/key" }.count }
    dictation.listen(into: terminal)
    XCTAssertTrue(microphone.started, "the microphone started without waiting")
    XCTAssertTrue(dictation.isListening)
    await speak(TestAudio.room(seconds: 1) + said + TestAudio.room(seconds: 1), into: microphone, of: dictation)
    dictation.stop()
    await until("typed") { terminal.typed.count == 1 }
    for _ in 0..<4 {
      dictation.listen(into: terminal)
      dictation.stop()
    }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(gets(), 1, "one pre-warm outstanding at a time")
    try await Task.sleep(for: .seconds(5))
    dictation.listen(into: terminal)
    dictation.stop()
    await until("pre-warmed again after the stalled one timed out") { gets() == 2 }
  }

  /// Catches a one-word answer trimmed away as room or dropped before the
  /// speech classifier hears it: "yes" clipped to 200 ms of voice goes from
  /// the microphone's samples through the trim, the gate and the service,
  /// and is typed.
  func testShortAnswerFromTheMicrophoneIsTyped() async throws {
    let service = Service()
    service.reply = { _ in "Yes." }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let yes = try await TestAudio.voice("Yes.", voicedFrames: 4)
    dictation.listen(into: terminal)
    await speak(TestAudio.room(seconds: 1.5) + yes + TestAudio.room(seconds: 0.2), into: microphone, of: dictation)
    dictation.stop()
    await until("the answer typed") { terminal.typed == ["Yes."] }
  }

  /// Catches a one-word answer with no room around it called "No speech":
  /// "yes" said from the tap that starts listening to the tap that stops it
  /// (0.4 s, its fading end cut by the stop) has nothing quieter in it to
  /// tell the word from, and is sent and typed.
  func testAnswerFromTapToTapIsTyped() async throws {
    let service = Service()
    service.reply = { _ in "Yes." }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let yes = try await TestAudio.voice("Yes.", voicedFrames: 8)
    XCTAssertEqual(yes.count, 8 * Recording.frameLength, "0.4 s")
    dictation.listen(into: terminal)
    await speak(yes, into: microphone, of: dictation)
    dictation.stop()
    await until("the answer typed") { terminal.typed == ["Yes."] }
  }

  /// Catches the bug the user reported: talking again after a quiet stretch
  /// not picked up. Two quiet sentences (-62 and -64 dBFS, as a phone on the
  /// desk hears them) 10 s apart go as one request holding all of both, the
  /// pause cut to its pads and the speech raised by up to 40 dB toward the
  /// target level; a -55 dBFS line used to send nothing of them ("No speech").
  func testQuietSpeechAfterALongPauseIsSentLeveled() async throws {
    final class Heard: @unchecked Sendable {
      let lock = NSLock()
      var audio: [[Float]] = []
    }
    let heard = Heard()
    let service = Service()
    service.reply = { data in
      let url = FileManager.default.temporaryDirectory.appending(path: "sent-\(UUID().uuidString).m4a")
      try? data.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      guard let file = try? AVAudioFile(forReading: url),
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: buffer)) != nil else { return "unreadable" }
      let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
      heard.lock.withLock { heard.audio.append(samples) }
      return "Open the config. Then run the tests."
    }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let first = try await TestAudio.speech("Open the config.", dB: -62, roomDB: -76)
    let second = try await TestAudio.speech("Then run the tests.", dB: -64, roomDB: -76)
    let audio = TestAudio.room(seconds: 1, dB: -76) + first + TestAudio.room(seconds: 10, dB: -76) + second
      + TestAudio.room(seconds: 1, dB: -76)
    dictation.listen(into: terminal)
    await speak(audio, into: microphone, of: dictation)
    dictation.stop()
    await until("typed", timeout: 10) { !terminal.typed.isEmpty }
    XCTAssertEqual(terminal.typed, ["Open the config. Then run the tests."])
    let sent = heard.lock.withLock { heard.audio }
    XCTAssertEqual(sent.count, 1, "one request")
    let samples = sent.first ?? []
    let said = first + second
    // Each sentence goes with at least 0.5 s of pad either side, more than its 0.5 s of room here.
    XCTAssertGreaterThanOrEqual(samples.count, said.count, "both sentences whole")
    XCTAssertLessThan(samples.count, said.count + 4 * TestAudio.rate, "the 10 s pause is cut")
    /// dBFS of each whole frame.
    func frames(_ x: [Float]) -> [Float] {
      stride(from: 0, to: x.count - Recording.frameLength + 1, by: Recording.frameLength)
        .map { Recording.loudness(x[$0..<$0 + Recording.frameLength]) }
    }
    /// dBFS of the 90th-percentile frame.
    func level(_ dB: [Float]) -> Float { dB.isEmpty ? -120 : dB.sorted()[dB.count * 9 / 10] }
    /// Frames within 20 dB of the 90th percentile: the speech, not the room.
    func loud(_ dB: [Float]) -> Int {
      let top = level(dB)
      return dB.filter { $0 >= top - 20 }.count
    }
    let input = frames(said), output = frames(samples)
    XCTAssertGreaterThanOrEqual(loud(output), loud(input), "every loud frame of both sentences")
    XCTAssertEqual(level(output), min(Recording.target, level(input) + Recording.maxGain), accuracy: 3,
                   "raised from \(level(input)) dBFS")
  }

  /// Catches replies typed in arrival order: "one" answers last but types first.
  func testSlowFirstRecordingStillTypesFirst() async {
    let service = Service()
    service.delay = { $0 == "one" ? 0.4 : 0 }
    let dictation = make(service)
    let terminal = Terminal()
    say(["one", "two", "three"], into: dictation, from: terminal)
    await until("typed in order") { terminal.typed.count == 3 }
    XCTAssertEqual(terminal.typed, ["one", "two", "three"])
    XCTAssertEqual(dictation.state, .idle)
  }

  /// Catches speech lost offline: recordings queue as offline and type in order once the network returns.
  func testOfflineRecordingsTypeWhenTheNetworkReturns() async {
    let service = Service()
    service.failure = TranscriptionFailure(problem: .offline, retriesByItself: true)
    let dictation = make(service)
    let terminal = Terminal()
    say(["one", "two"], into: dictation, from: terminal)
    await until("queued offline") { dictation.state == .failed(queued: 2, problem: .offline) }
    XCTAssertEqual(terminal.typed, [])
    service.failure = nil
    dictation.networkReturned()
    await until("typed after the network returned") { terminal.typed.count == 2 }
    XCTAssertEqual(terminal.typed, ["one", "two"])
    XCTAssertEqual(dictation.state, .idle)
  }

  /// Catches a refused key retried in a loop or dropped: it waits, says so once, and goes on the user's retry.
  func testRefusedKeyWaitsForTheUser() async {
    let service = Service()
    service.failure = TranscriptionFailure(problem: .badKey, retriesByItself: false)
    let dictation = make(service)
    let terminal = Terminal()
    say(["one", "two"], into: dictation, from: terminal)
    await until("held for the key") { dictation.state == .failed(queued: 2, problem: .badKey) }
    XCTAssertEqual(terminal.notices.count, 1)
    dictation.networkReturned()
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(service.calls, 2, "a refused key is not retried by itself")
    service.failure = nil
    dictation.retry()
    await until("typed after retry") { terminal.typed == ["one", "two"] }
  }

  /// Catches a discarded queue typing later.
  func testDiscardForgetsTheQueue() async {
    let service = Service()
    service.failure = TranscriptionFailure(problem: .other("Invalid audio"), retriesByItself: false)
    let dictation = make(service)
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    await until("failed") { dictation.state == .failed(queued: 1, problem: .other("Invalid audio")) }
    dictation.discard()
    XCTAssertEqual(dictation.state, .idle)
    service.failure = nil
    dictation.retry()
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(terminal.typed, [])
  }

  /// Catches every part's request held open at once (a long backlog
  /// through an outage): two at most are in flight, the rest go in order.
  func testAtMostTwoRequestsInFlight() async {
    let service = Service()
    service.delay = { _ in 0.15 }
    let dictation = make(service)
    let terminal = Terminal()
    let words = ["one", "two", "three", "four", "five"]
    say(words, into: dictation, from: terminal)
    await until("all typed") { terminal.typed.count == words.count }
    XCTAssertEqual(terminal.typed, words)
    XCTAssertEqual(service.mostInFlight, 2)
  }

  /// Catches a success elsewhere defeating a failed part's backoff: the
  /// failed part goes again at its own deadline (2 s), not when another answers.
  func testSuccessElsewhereKeepsAFailedPartsRetryDeadline() async {
    let service = Service()
    service.fails = { $0 == "busy" ? TranscriptionFailure(problem: .other("Too many requests"), retriesByItself: true) : nil }
    service.delay = { $0 == "busy" ? 0 : 0.1 }
    let dictation = make(service)
    let terminal = Terminal()
    let start = ContinuousClock.now
    say(["busy", "ok"], into: dictation, from: terminal)
    await until("the other part answered") { service.calls("ok") == 1 }
    try? await Task.sleep(for: .milliseconds(400))
    XCTAssertEqual(service.calls("busy"), 1, "retried when another part succeeded")
    await until("retried at its deadline") { service.calls("busy") == 2 }
    XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(1_900))
    dictation.discard()
  }

  /// Catches a late reply typed into whatever the tab shows by then: another
  /// tmux session, or the local prompt after the connection closed. The text
  /// goes to the clipboard, joined in order, and the strip says so.
  func testTextForASessionTheTabNoLongerShowsIsCopied() async {
    let service = Service()
    service.delay = { _ in 0.2 }
    let dictation = make(service)
    let moved = Terminal(), closed = Terminal()
    say(["one"], into: dictation, from: moved)
    say(["two"], into: dictation, from: closed)
    moved.dictationDestination = DictationDestination(host: Terminal.host, tmuxSession: "other")
    closed.dictationDestination = nil
    await until("copied") { pasteboard.string == "one two" }
    XCTAssertEqual(moved.typed + closed.typed, [])
    XCTAssertEqual(dictation.note, .copied)
  }

  /// Catches text said at the local prompt typed into the session the tab opened meanwhile.
  func testTextSaidAtTheLocalPromptIsCopied() async {
    let service = Service()
    service.delay = { _ in 0.2 }
    let dictation = make(service)
    let terminal = Terminal()
    terminal.dictationDestination = nil
    say(["one"], into: dictation, from: terminal)
    terminal.dictationDestination = DictationDestination(host: Terminal.host, tmuxSession: "main")
    await until("copied") { pasteboard.string == "one" }
    XCTAssertEqual(terminal.typed, [])
  }

  /// Catches speech lost with its tab: a closed tab's text is copied.
  func testTextForAClosedTabIsCopied() async {
    let dictation = make(Service())
    var terminal: Terminal? = Terminal()
    let id = dictation.reserve(parts: 1, for: terminal!)[0]
    terminal = nil
    dictation.send(Data("one".utf8), for: id)
    await until("copied") { pasteboard.string == "one" }
  }

  /// Catches a reconnect of the same tab into the same session treated as another session.
  func testReconnectIntoTheSameSessionStillTypes() async {
    let service = Service()
    service.delay = { _ in 0.2 }
    let dictation = make(service)
    let terminal = Terminal()
    let connection = NSObject()
    say(["one"], into: dictation, from: terminal)
    terminal.dictationDestination = DictationDestination(host: Terminal.host, tmuxSession: "main", connection: connection)
    await until("typed") { terminal.typed == ["one"] }
    XCTAssertNil(pasteboard.string)
    XCTAssertNil(dictation.note)
  }

  /// Catches dictation adding to text the user copied since: its own copies
  /// join, but what something else put on the clipboard is replaced.
  func testCopiesJoinOnlyDictationsOwnClipboardText() async {
    let dictation = make(Service())
    let terminal = Terminal()
    terminal.dictationDestination = nil
    say(["one"], into: dictation, from: terminal)
    await until("copied") { pasteboard.string == "one" }
    pasteboard.string = "copied by hand"
    say(["two"], into: dictation, from: terminal)
    await until("replaced") { pasteboard.string == "two" }
  }

  /// Catches queued speech held in memory or lost when the app quits: each
  /// part waits as a file, the file goes once its text is out, and what an
  /// earlier launch left is transcribed in order and copied, never typed.
  func testSpeechWaitsOnDiskAndOutlivesTheApp() async {
    let service = Service()
    service.failure = TranscriptionFailure(problem: .badKey, retriesByItself: false)
    let spool = spool()
    let quit = make(service, spool: spool)
    let terminal = Terminal()
    say(["one", "two"], into: quit, from: terminal)
    await until("held for the key") { quit.state == .failed(queued: 2, problem: .badKey) }
    XCTAssertEqual(files(in: spool).map { try? Data(contentsOf: spool.directory.appending(path: $0)) },
                   [Data("one".utf8), Data("two".utf8)])
    service.failure = nil
    let relaunched = make(service, spool: SpeechSpool(directory: spool.directory))
    relaunched.transcribeLeftovers()
    await until("copied in spoken order") { pasteboard.string == "one two" }
    XCTAssertEqual(terminal.typed, [])
    await until("files let go") { files(in: spool).isEmpty }
    XCTAssertEqual(relaunched.state, .idle)
  }

  // MARK: - Return

  /// Catches the bug the user reported: Return while the mic listened went
  /// to the shell at once, and the speech typed at the next prompt once the
  /// mic was stopped. Return stops listening; the speech types, then one Enter.
  func testReturnWhileListeningTypesTheSpeechThenEntersOnce() async throws {
    let service = Service()
    service.reply = { _ in "Open the config." }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    let said = try await TestAudio.speech("Open the config.")
    dictation.listen(into: terminal)
    await speak(TestAudio.room(seconds: 1) + said + TestAudio.room(seconds: 1), into: microphone, of: dictation)
    terminal.pressReturn(in: dictation)
    XCTAssertFalse(dictation.isListening, "Return stops listening")
    XCTAssertEqual(terminal.typed, [], "Return waits for the speech")
    await until("typed, then Return") { terminal.typed.count == 2 }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(terminal.typed, ["Open the config.", Terminal.enter])
    XCTAssertEqual(terminal.notices, [])
    XCTAssertEqual(dictation.state, .idle)
  }

  /// Catches Return going ahead of speech still being transcribed after the
  /// mic stopped: it waits for every recording said into the terminal.
  func testReturnWhileTranscribingWaitsForTheText() async {
    let service = Service()
    service.delay = { $0 == "one" ? 0.4 : 0.1 }
    let dictation = make(service)
    let terminal = Terminal()
    say(["one", "two"], into: dictation, from: terminal)
    terminal.pressReturn(in: dictation)
    XCTAssertEqual(terminal.typed, [])
    await until("both typed, then Return") { terminal.typed.count == 3 }
    XCTAssertEqual(terminal.typed, ["one", "two", Terminal.enter])
  }

  /// Catches a Return that waited for speech holding none running whatever
  /// was at the prompt: nothing goes, and the terminal says why.
  func testReturnAfterNoSpeechSendsNothingAndSaysWhy() async {
    let service = Service()
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal()
    dictation.listen(into: terminal)
    await speak(TestAudio.room(seconds: 2), into: microphone, of: dictation)
    terminal.pressReturn(in: dictation)
    await until("said why") { terminal.notices == ["Not sent. No speech heard."] }
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(terminal.typed, [])
    XCTAssertEqual(service.calls, 0)
  }

  /// Catches a Return held up by a failed transcription going without its
  /// text, or the speech dropped, and then every later Return in the tab
  /// swallowed while the failure lasts: the first says why in the failure's
  /// words and sends nothing, the next goes at once, and the speech stays
  /// queued and types on retry with no Enter after it.
  func testReturnHeldByAFailureSaysWhyOnceThenReturnGoes() async {
    let service = Service()
    service.failure = TranscriptionFailure(problem: .noCredit, retriesByItself: false)
    let dictation = make(service)
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    terminal.pressReturn(in: dictation)
    await until("said why") { terminal.notices.last == "Not sent. OpenRouter is out of credit." }
    XCTAssertEqual(dictation.state, .failed(queued: 1, problem: .noCredit), "the speech stays queued")
    XCTAssertEqual(terminal.typed, [])
    let notices = terminal.notices.count
    terminal.pressReturn(in: dictation)
    XCTAssertEqual(terminal.typed, [Terminal.enter], "the next Return goes at once")
    XCTAssertEqual(terminal.notices.count, notices)
    XCTAssertEqual(dictation.state, .failed(queued: 1, problem: .noCredit), "the speech stays queued")
    service.failure = nil
    dictation.retry()
    await until("typed on retry") { terminal.typed.count == 2 }
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(terminal.typed, [Terminal.enter, "one"])
  }

  /// Catches a second Return while the first waits sending a second Enter:
  /// one goes after the text, and a Return once nothing is on its way goes at once.
  func testSecondReturnWhileWaitingSendsNothingMore() async {
    let service = Service()
    service.delay = { _ in 0.3 }
    let dictation = make(service)
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    terminal.pressReturn(in: dictation)
    terminal.pressReturn(in: dictation)
    await until("typed, then Return") { terminal.typed.contains("one") }
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(terminal.typed, ["one", Terminal.enter])
    terminal.pressReturn(in: dictation)
    XCTAssertEqual(terminal.typed, ["one", Terminal.enter, Terminal.enter])
  }

  /// Catches a Return that waited for speech running a command in the tmux
  /// session the tab moved to meanwhile: the text is copied, nothing goes,
  /// and the terminal says why.
  func testReturnForATabNowShowingAnotherSessionSendsNothing() async {
    let service = Service()
    service.delay = { _ in 0.2 }
    let dictation = make(service)
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    terminal.pressReturn(in: dictation)
    terminal.dictationDestination = DictationDestination(host: Terminal.host, tmuxSession: "other")
    await until("copied") { pasteboard.string == "one" }
    XCTAssertEqual(terminal.typed, [])
    XCTAssertEqual(terminal.notices, ["Not sent. Dictated text copied: this tab shows another session now."])
  }

  /// Catches Return held up, or listening stopped, by speech that isn't this
  /// terminal's: with none of its own on its way, Return goes at once, and
  /// the mic listening into another terminal keeps listening.
  func testReturnWithoutItsOwnSpeechGoesAtOnce() async {
    let service = Service()
    service.delay = { _ in 0.3 }
    let microphone = TestMicrophone()
    let dictation = make(service, microphone: microphone)
    let terminal = Terminal(), other = Terminal()
    say(["one"], into: dictation, from: other)
    dictation.listen(into: other)
    terminal.pressReturn(in: dictation)
    XCTAssertEqual(terminal.typed, [Terminal.enter])
    XCTAssertTrue(dictation.isListening)
    dictation.stop()
    await until("the other terminal's speech typed") { other.typed == ["one"] }
  }

  // MARK: - Cleanup

  private func make(_ service: Service, cleanup: DictationCleanup?, words: [String] = [], spool: SpeechSpool? = nil) -> Dictation {
    Dictation(transcriber: { service }, cleanup: { cleanup }, words: { words }, spool: spool ?? self.spool(), pasteboard: pasteboard)
  }

  private func server(_ answer: @escaping @Sendable ([String: Any]) -> ReplayServer.Reply?) async throws -> ReplayServer {
    let server = try await ReplayServer(answer: answer)
    addTeardownBlock { server.stop() }
    return server
  }

  /// The transcript a cleanup request carries.
  private nonisolated static func transcript(_ request: [String: Any]) -> String? {
    guard let user = (request["messages"] as? [[String: Any]])?.last?["content"] as? String,
          let data = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any] else { return nil }
    return data["transcript"] as? String
  }

  /// Catches speech sent to the cleanup model with cleanup off: nothing is
  /// sent and the transcript types as it came.
  func testCleanupOffSendsNothing() async throws {
    let server = try await server { _ in RecordedCleanup.cleaned }
    let dictation = make(Service(), cleanup: nil)
    let terminal = Terminal()
    say(["um open the readme"], into: dictation, from: terminal)
    await until("typed") { terminal.typed == ["um open the readme"] }
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(server.requests.count, 0)
  }

  /// Catches the cleaned text not typed, typed twice, or the waiting strip
  /// saying nothing about it: while cleanup runs the strip says "Cleaning
  /// up", the audio is still spooled, and then the cleaned text types once.
  func testCleanedTextTypesOnceAfterCleaningUp() async throws {
    var reply = RecordedCleanup.cleaned
    reply.delay = 0.5
    let server = try await server { [reply] _ in reply }
    let spool = spool()
    let dictation = make(Service(), cleanup: DictationCleanup(key: "k", baseURL: server.baseURL), spool: spool)
    let terminal = Terminal()
    say(["Um so uh open the readme no the changelog and add a line for the n stack flag"], into: dictation, from: terminal)
    await until("cleaning up") { dictation.state == .cleaningUp(pending: 1) }
    XCTAssertEqual(files(in: spool).count, 1, "the audio waits until the text is typed")
    await until("typed") { !terminal.typed.isEmpty }
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(terminal.typed, ["Open the changelog and add a line for the nstack flag."])
    XCTAssertEqual(server.requests.count, 1)
    XCTAssertEqual(dictation.state, .idle)
    await until("files let go") { files(in: spool).isEmpty }
  }

  /// Catches a cleanup failure treated as a dictation failure or losing
  /// words: a refused key and a cleanup that never answers each type the
  /// exact transcript, and the strip shows no failure.
  func testCleanupFailureTypesTheTranscript() async throws {
    for reply in [RecordedCleanup.badKey, nil] {
      let server = try await server { _ in reply }
      let cleanup = DictationCleanup(key: "k", baseURL: server.baseURL, deadline: .milliseconds(300))
      let dictation = make(Service(), cleanup: cleanup)
      let terminal = Terminal()
      say(["um open the readme"], into: dictation, from: terminal)
      await until("typed") { terminal.typed == ["um open the readme"] }
      XCTAssertEqual(dictation.state, .idle)
      XCTAssertEqual(terminal.notices, [])
    }
  }

  /// Catches the words to get right missing from either request: they go
  /// to transcription and to cleanup as its vocabulary.
  func testWordsReachTranscriptionAndCleanup() async throws {
    let server = try await server { _ in RecordedCleanup.cleaned }
    let service = Service()
    let dictation = make(service, cleanup: DictationCleanup(key: "k", baseURL: server.baseURL), words: ["nstack", "omp", "tmux", "Term"])
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    await until("typed") { terminal.typed.count == 1 }
    XCTAssertEqual(service.words, [["nstack", "omp", "tmux", "Term"]])
    let user = try XCTUnwrap((server.requests.first?["messages"] as? [[String: Any]])?.last?["content"] as? String)
    let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any])
    XCTAssertEqual(data["vocabulary"] as? [String], ["nstack", "omp", "tmux", "Term"])
  }

  /// Catches cleaned text typed in the order cleanup answers: the first
  /// recording's cleanup answers last but its text still types first.
  func testCleanedRecordingsTypeInSpokenOrder() async throws {
    let server = try await server { request in
      let said = Self.transcript(request) ?? ""
      let content = #"{\"text\":\"\#(said.uppercased())\"}"#
      return ReplayServer.Reply(status: 200, body: RecordedCleanup.chat(content), delay: said == "one" ? 0.5 : 0)
    }
    let dictation = make(Service(), cleanup: DictationCleanup(key: "k", baseURL: server.baseURL))
    let terminal = Terminal()
    say(["one", "two"], into: dictation, from: terminal)
    await until("both typed") { terminal.typed.count == 2 }
    XCTAssertEqual(terminal.typed, ["ONE", "TWO"])
  }

  /// Catches the bug where text arriving while the tab's SSH connection was
  /// lost went into the dead channel and its audio was deleted: it waits,
  /// shown as offline, audio kept, neither typed nor copied, and types once,
  /// in spoken order, when the tab can take input again.
  func testTextWaitsWhileTheConnectionIsLost() async throws {
    let spool = spool()
    let dictation = make(Service(), spool: spool)
    let terminal = Terminal()
    terminal.dictationDestination?.acceptsInput = false
    say(["one", "two"], into: dictation, from: terminal)
    await until("held offline") { dictation.state == .failed(queued: 2, problem: .offline) }
    try await Task.sleep(for: .milliseconds(1_500))
    XCTAssertEqual(terminal.typed, [])
    XCTAssertNil(pasteboard.string)
    XCTAssertEqual(files(in: spool).count, 2, "the audio waits with the text")
    terminal.dictationDestination?.acceptsInput = true
    await until("typed after the reconnect") { terminal.typed.count == 2 }
    try await Task.sleep(for: .milliseconds(1_500))
    XCTAssertEqual(terminal.typed, ["one", "two"], "once each, in order")
    XCTAssertEqual(dictation.state, .idle)
    await until("files let go") { files(in: spool).isEmpty }
  }

  /// Catches a word list longer than the bound sent whole: words past 400
  /// characters go to neither transcription nor cleanup.
  func testWordsPastTheBoundAreNotSent() async throws {
    let server = try await server { _ in RecordedCleanup.cleaned }
    let service = Service()
    let long = String(repeating: "a", count: 398)
    let dictation = make(service, cleanup: DictationCleanup(key: "k", baseURL: server.baseURL), words: [long, "b"])
    let terminal = Terminal()
    say(["one"], into: dictation, from: terminal)
    await until("typed") { terminal.typed.count == 1 }
    XCTAssertEqual(service.words, [[long]])
    let user = try XCTUnwrap((server.requests.first?["messages"] as? [[String: Any]])?.last?["content"] as? String)
    let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any])
    XCTAssertEqual(data["vocabulary"] as? [String], [long])
  }

  /// Catches the app's own cleanup ignoring the setting: with Clean Up
  /// Dictation turned off and stored, `openRouterCleanup` sends nothing; on,
  /// the same path reaches the server.
  func testStoredOffSendsNothingThroughTheAppsCleanup() async throws {
    let server = try await server { _ in RecordedCleanup.cleaned }
    let was = AppSettings.shared.cleansUpDictation
    setenv("TERM_OPENROUTER_KEY", "k", 1)
    setenv("TERM_OPENROUTER_BASE_URL", server.baseURL.absoluteString, 1)
    addTeardownBlock { @MainActor in
      AppSettings.shared.cleansUpDictation = was
      unsetenv("TERM_OPENROUTER_KEY")
      unsetenv("TERM_OPENROUTER_BASE_URL")
    }
    AppSettings.shared.cleansUpDictation = false
    let dictation = Dictation(transcriber: { Service() }, cleanup: Dictation.openRouterCleanup, spool: spool(), pasteboard: pasteboard)
    let terminal = Terminal()
    say(["um open the readme"], into: dictation, from: terminal)
    await until("typed as said") { terminal.typed == ["um open the readme"] }
    XCTAssertEqual(server.requests.count, 0)
    AppSettings.shared.cleansUpDictation = true
    say(["Um so uh open the readme no the changelog and add a line for the n stack flag"], into: dictation, from: terminal)
    await until("cleaned") { terminal.typed.count == 2 }
    XCTAssertEqual(terminal.typed.last, "Open the changelog and add a line for the nstack flag.")
    XCTAssertEqual(server.requests.count, 1)
  }
}

final class DictationDestinationTests: XCTestCase {
  /// Catches text typed into a session it was not said into: only the same
  /// tmux session on the same host (a reconnect into it included) or, with no
  /// session known, the same connection takes it.
  func testSameSessionOrSameConnectionOnly() {
    let host = UUID(), otherHost = UUID()
    let connection = NSObject(), replacement = NSObject()
    let said = DictationDestination(host: host, tmuxSession: "main", connection: connection)
    XCTAssertTrue(said.admits(DictationDestination(host: host, tmuxSession: "main", connection: replacement)), "a reconnect into the session")
    XCTAssertFalse(said.admits(DictationDestination(host: host, tmuxSession: "work", connection: connection)), "another session")
    XCTAssertFalse(said.admits(DictationDestination(host: otherHost, tmuxSession: "main", connection: replacement)), "the same name on another host")
    XCTAssertFalse(said.admits(DictationDestination(host: host, tmuxSession: nil, connection: connection)), "detached from tmux")
    XCTAssertFalse(said.admits(nil), "the local prompt")
    let unnamed = DictationDestination(host: host, tmuxSession: nil, connection: connection)
    XCTAssertTrue(unnamed.admits(DictationDestination(host: host, tmuxSession: "main", connection: connection)),
                  "the same connection, its session named since")
    XCTAssertFalse(unnamed.admits(DictationDestination(host: host, tmuxSession: nil, connection: replacement)), "a new connection")
    XCTAssertFalse(DictationDestination(host: host, tmuxSession: nil).admits(DictationDestination(host: host, tmuxSession: nil)),
                   "a connection that is gone")
  }
}
