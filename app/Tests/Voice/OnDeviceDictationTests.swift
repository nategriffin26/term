import HexDictation
import Synchronization
import XCTest
@testable import Term

/// Dictation on this iPhone: a stopped recording's samples, as recorded and
/// with the buffer the microphone was filling at the stop, wait on disk and
/// go to the speech model, and its text types once where it was said.
@MainActor
final class OnDeviceDictationTests: XCTestCase {
  private final class Target: DictationTarget {
    static let host = UUID()
    /// A Return, in `typed` among the text, as the shell receives both.
    static let enter = "⏎"
    let dictationKeepsLineBreaks: Bool
    var typed: [String] = []
    var dictationDestination: DictationDestination? = DictationDestination(host: Target.host, tmuxSession: "main")
    init(keepsLineBreaks: Bool) { dictationKeepsLineBreaks = keepsLineBreaks }
    func typeDictation(_ text: String) { typed.append(text) }
    func dictationNotice(_ text: String) {}
    func dictationNeedsSettings() {}

    /// Return as `TerminalView.send` sends it: at once, or once the speech said here has typed.
    func pressReturn(in dictation: Dictation) {
      let waits = dictation.finish(self) { [weak self] typed in if typed { self?.typed.append(Target.enter) } }
      if !waits { typed.append(Target.enter) }
    }
  }

  /// Hands over `tail` after the stop, as MicrophoneCapture hands over the
  /// buffer it was filling: its samples reach dictation before `finished`.
  private final class TailMicrophone: Microphone {
    var onSamples: (@Sendable ([Float]) -> Void)?
    let tail: [Float]
    init(tail: [Float]) { self.tail = tail }
    func start(_ done: @escaping @MainActor @Sendable (Error?) -> Void) { MainActor.assumeIsolated { done(nil) } }
    func stop(then finished: @escaping @MainActor @Sendable () -> Void) {
      onSamples?(tail)
      DispatchQueue.main.async { MainActor.assumeIsolated { finished() } }
    }
  }

  private struct EngineUnavailable: LocalizedError {
    var errorDescription: String? { "Apple's speech recognition can't dictate English on this device." }
  }

  private let said: [Float] = (0..<16_000).map { sinf(Float($0) / 20) * 0.01 }
  private let tail: [Float] = Array(repeating: 0.02, count: 1_600)
  private let list = "Shopping list:\n- Eggs\n- Milk"
  private lazy var directory = FileManager.default.temporaryDirectory.appending(path: "spool-\(UUID().uuidString)")

  private func until(_ what: String, _ done: () -> Bool) async {
    let end = Date().addingTimeInterval(5)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(done(), what)
  }

  private func spooled() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
  }

  /// Dictation on this iPhone whose engine answers with `engine`.
  private func make(engine: @escaping Dictation.OnDeviceDictation) -> (Dictation, TailMicrophone) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let directory = directory
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let microphone = TailMicrophone(tail: tail)
    let dictation = Dictation(transcriber: { nil }, onDevice: { DictationPreferences() }, engine: engine, microphone: { onSamples, _ in
      microphone.onSamples = onSamples
      return microphone
    }, spool: SpeechSpool(directory: directory), pasteboard: .withUniqueName())
    return (dictation, microphone)
  }

  private func say(into dictation: Dictation, _ microphone: TailMicrophone, from target: Target) async {
    dictation.listen(into: target)
    microphone.onSamples?(said)
    await until("heard") { dictation.state != .listening(HeardLevels()) }
    dictation.stop()
  }

  private func result() -> DictationResult {
    DictationResult(text: list, heard: "shopping list eggs milk", engine: .parakeetV2,
                    transcribeSeconds: 0, cleanupSeconds: 0, taggerRan: true)
  }

  /// Bugs: Hex's list typed into a terminal pressed Enter at each line break
  /// and ran half a sentence; the note lost the list's lines; the last words
  /// before the stop tap were dropped; the recording was leveled or cut
  /// before the speech model heard it.
  func testTextTypesOneLineIntoATerminalAndKeepsItsLinesInANote() async {
    let heard = Mutex<[[Float]]>([])
    let result = result()
    for keepsLineBreaks in [false, true] {
      let (dictation, microphone) = make { samples, _ in
        heard.withLock { $0.append(samples) }
        return result
      }
      let target = Target(keepsLineBreaks: keepsLineBreaks)
      await say(into: dictation, microphone, from: target)
      await until("typed") { !target.typed.isEmpty }
      XCTAssertEqual(target.typed, [keepsLineBreaks ? list : "Shopping list: - Eggs - Milk"])
      XCTAssertEqual(dictation.state, .idle)
    }
    XCTAssertEqual(heard.withLock { $0 }, [said + tail, said + tail])
    await until("spool emptied") { spooled().isEmpty }
  }

  /// Bug: a recording the engine couldn't turn into text yet (Apple Speech
  /// without its model, Parakeet not ready) was given up, and what was said
  /// was lost. It waits on disk with the failure shown, goes again on the
  /// strip's tap and when the speech model is ready, and types once.
  func testRecordingTheEngineCannotTakeYetWaitsAndTypesOnRetry() async {
    let ready = Mutex(false)
    let attempts = Mutex(0)
    let result = result()
    let (dictation, microphone) = make { _, _ in
      attempts.withLock { $0 += 1 }
      guard ready.withLock({ $0 }) else { throw EngineUnavailable() }
      return result
    }
    let target = Target(keepsLineBreaks: false)
    let failure = VoiceState.failed(queued: 1, problem: .other(EngineUnavailable().localizedDescription))
    await say(into: dictation, microphone, from: target)
    await until("held with its failure") { dictation.state == failure }
    XCTAssertEqual(spooled().map { URL(filePath: $0).pathExtension }, [SpeechSpool.samples], "the samples wait on disk")

    let tried = attempts.withLock { $0 }
    dictation.retry()
    await until("went again on the tap") { attempts.withLock { $0 } > tried }
    await until("held again") { dictation.state == failure }
    XCTAssertEqual(target.typed, [])

    ready.withLock { $0 = true }
    dictation.engineReady()
    await until("typed") { !target.typed.isEmpty }
    XCTAssertEqual(target.typed, ["Shopping list: - Eggs - Milk"])
    await until("spool emptied") { spooled().isEmpty }
    XCTAssertEqual(dictation.state, .idle)
  }

  /// Catches the bug the user reported: Return while the mic listened went
  /// to the shell at once, and the speech typed at the next prompt once the
  /// mic was stopped. Return stops listening; the speech, its last buffer
  /// included, types, then one Enter.
  func testReturnWhileListeningTypesTheSpeechThenEntersOnce() async {
    let heard = Mutex<[[Float]]>([])
    let result = result()
    let (dictation, microphone) = make { samples, _ in
      heard.withLock { $0.append(samples) }
      return result
    }
    let target = Target(keepsLineBreaks: false)
    dictation.listen(into: target)
    microphone.onSamples?(said)
    await until("heard") { dictation.state != .listening(HeardLevels()) }
    target.pressReturn(in: dictation)
    XCTAssertFalse(dictation.isListening, "Return stops listening")
    XCTAssertEqual(target.typed, [], "Return waits for the speech")
    await until("typed, then Return") { target.typed.count == 2 }
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(target.typed, ["Shopping list: - Eggs - Milk", Target.enter])
    XCTAssertEqual(heard.withLock { $0 }, [said + tail])
  }
}
