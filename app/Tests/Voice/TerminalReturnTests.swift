import XCTest
@testable import Term

/// Return in a terminal while speech said into it is on its way, through the
/// app's own dictation (`Dictation.shared`) to a server replaying OpenRouter.
@MainActor
final class TerminalReturnTests: XCTestCase {
  private final class Stub: TerminalViewDelegate {
    let destination = DictationDestination(host: UUID(), tmuxSession: "main")
    var notices: [String] = []
    func terminalView(_ view: TerminalView, voiceNotice text: String) { notices.append(text) }
    func terminalViewDictationDestination(_ view: TerminalView) -> DictationDestination? { destination }
    func terminalView(_ view: TerminalView, didChangeFontSize pointSize: CGFloat) {}
    func terminalView(_ view: TerminalView, paste clip: Clip) -> Bool { false }
    func terminalView(_ view: TerminalView, insertFrom source: InsertSource) {}
    func terminalView(_ view: TerminalView, didSizeGrid grid: GridSize) {}
    func terminalViewOpensVoiceSettings(_ view: TerminalView) {}
    func terminalViewHasEdgeBand(_ view: TerminalView) -> Bool { false }
    func terminalViewDoubleTapped(_ view: TerminalView) -> Bool { false }
  }

  private func until(_ what: String, _ done: () -> Bool) async {
    let end = Date().addingTimeInterval(5)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(done(), what)
  }

  /// Catches the bug the user reported: Return (typed twice) while the
  /// speech was still on its way went to the shell at once, and the text
  /// typed at the next prompt. The shell gets the text, then one Enter.
  func testReturnWhileTheSpeechIsOnItsWayEntersOnceAfterItsText() async throws {
    let server = try await ReplayServer(ReplayServer.Reply(status: 200, body: #"{"text":"git status"}"#, delay: 0.3))
    let cleansUp = AppSettings.shared.cleansUpDictation
    setenv("TERM_OPENROUTER_KEY", "k", 1)
    setenv("TERM_OPENROUTER_BASE_URL", server.baseURL.absoluteString, 1)
    AppSettings.shared.cleansUpDictation = false
    let dictation = Dictation.shared
    // Speech left in the app's queue would type, or fail, ahead of this test's.
    dictation.discard()
    addTeardownBlock { @MainActor in
      dictation.discard()
      server.stop()
      AppSettings.shared.cleansUpDictation = cleansUp
      unsetenv("TERM_OPENROUTER_KEY")
      unsetenv("TERM_OPENROUTER_BASE_URL")
    }
    let view = TerminalView(session: try XCTUnwrap(Session(localCols: 40, rows: 5)))
    let stub = Stub()
    view.delegate = stub
    var shell = ""
    view.session.onOutput = { shell += String(decoding: $0, as: UTF8.self) }
    dictation.send(Data("audio".utf8), for: dictation.reserve(parts: 1, for: view)[0])
    view.insertText("\n")
    view.insertText("\r")
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(shell, "", "Return waits for the speech")
    await until("typed, then Return") { shell.hasSuffix("\r") }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(shell, "git status\r")
    XCTAssertEqual(stub.notices, [])
  }
}
