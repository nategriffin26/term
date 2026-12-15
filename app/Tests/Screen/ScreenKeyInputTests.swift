import UIKit
import XCTest
@testable import Term

/// The Screen's key input driven as the iOS 27 software keyboard drives it
/// for slide to type, through a real session, as the Mac receives it.
@MainActor
final class ScreenKeyInputTests: XCTestCase {
  private typealias Sent = ScreenSessionTests.Sent

  /// Stands in for the Screen view: tells the input when the Mac's caret may have moved.
  private final class Surface: ScreenSurface {
    weak var input: ScreenKeyInput?
    func pointerMoved() {}
    func cursorChanged() {}
    func releaseKeys() {}
    func typingInterrupted() { input?.forgetTyped() }
  }

  private var session: ScreenSession!
  private var engine: ScreenSessionTests.FakeEngine!
  private var input: ScreenKeyInput!
  private let surface = Surface()
  private let mac = Host(alias: "mac", hostname: "127.0.0.1", user: "user")

  override func setUp() async throws {
    session = ScreenSession(engines: ScreenEngines(
      host: { [unowned self] _, onEvent in
        engine = ScreenSessionTests.FakeEngine(onEvent)
        return engine
      },
      sharing: { _, _, onEvent in ScreenSessionTests.FakeEngine(onEvent) }),
      pasteboard: ScreenSessionTests.FakePasteboard())
    session.choose(mac)
    session.setSharedClipboard(false)
    session.setShown(true)
    engine.onEvent(.welcome(ScreenWire.Welcome(name: "Mac", displays: [ScreenSessionTests.builtIn], locked: false,
                                              access: .init(screen: true, input: true), pointer: .init(x: 10, y: 10))))
    input = ScreenKeyInput()
    input.session = session
    surface.input = input
    session.surface = surface
    engine.sent = []
  }

  override func tearDown() async throws {
    session.disconnect()
  }

  private var delete: [Sent] { [.key(MacKey.delete, down: true), .key(MacKey.delete, down: false)] }

  private func textBeforeCaret(_ count: Int) -> String {
    let caret = input.selectedTextRange!.start
    return input.text(in: input.textRange(from: input.position(from: caret, offset: -count)!, to: caret)!)!
  }

  /// Delete after a swipe, as measured: each character selected, then deleted.
  private func deleteSwipedWord(_ length: Int) {
    for _ in 0..<length {
      let end = input.selectedTextRange!.end
      input.selectedTextRange = input.textRange(from: input.position(from: end, offset: -1)!, to: end)
      input.deleteBackward()
    }
  }

  // Bug: swiped words reaching the Mac run together or with a doubled space, or a swiped word deleted only in part.
  func testSwipedWordsArriveWholeAndDeleteWhole() {
    input.insertText("hello")
    XCTAssertEqual(textBeforeCaret(5), "hello", "the keyboard sees the word, so the next swipe starts with a space")
    input.insertText(" world")
    XCTAssertEqual(engine.sent, [.text("hello"), .text(" world")])
    engine.sent = []
    deleteSwipedWord(5)
    XCTAssertEqual(engine.sent, Array([[Sent]](repeating: delete, count: 5).joined()))
  }

  // Bug: a candidate tapped for a swiped word typed after it; autocorrect rewriting tapped text on the Mac.
  func testCandidatesReplaceSwipedWordsOnlyAndTappedTextStays() {
    input.insertText("to")
    let caret = input.selectedTextRange!.end
    input.replace(input.textRange(from: input.position(from: caret, offset: -2)!, to: caret)!, withText: "too")
    input.insertText(" ")
    XCTAssertEqual(engine.sent, [.text("to"), .text("o"), .text(" ")])
    engine.sent = []

    for key in ["t", "e", "h"] { input.insertText(key) }
    let end = input.selectedTextRange!.end
    input.replace(input.textRange(from: input.position(from: end, offset: -3)!, to: end)!, withText: "the")
    input.insertText(" ")
    XCTAssertEqual(engine.sent, [.text("t"), .text("e"), .text("h"), .text(" ")], "typed key by key, sent as typed")
    XCTAssertEqual(textBeforeCaret(8), "too teh ")
  }

  // Bug: after a click on the Mac, a swiped word spaced (or a word deleted) by text the caret is no longer after.
  func testAClickOrKeyElsewhereForgetsTheTypedText() {
    input.insertText("hello")
    session.click(.left, at: CGPoint(x: 100, y: 100))
    XCTAssertEqual(textBeforeCaret(5), "     ")
    input.insertText("there")
    session.press(MacKey.leftArrow)
    XCTAssertEqual(textBeforeCaret(5), "     ", "a key from the Edit row")
    input.insertText("again")
    input.insertText("\n")
    XCTAssertEqual(textBeforeCaret(5), "     ", "Return")
    XCTAssertEqual(engine.sent.last, .key(MacKey.returnKey, down: false))
  }

  // Bug: ⌘ held from the toolbar turning a typed C into text; or, latched after a swipe, the keyboard still
  // reading the swiped word and putting a space before the C, which would go as ⌘Space.
  func testCharactersWithAModifierHeldGoAsKeys() {
    input.insertText("hi")
    session.tapModifier(.command)
    XCTAssertEqual(textBeforeCaret(2), "  ", "no word before the caret: the keyboard adds no space")
    engine.sent = []
    input.insertText("c")
    let c = MacKey.code(for: Character("c"))!.code
    XCTAssertEqual(engine.sent, [.key(c, down: true), .key(c, down: false), .modifiers([])])
    XCTAssertEqual(textBeforeCaret(2), "  ")
  }

  // Bug: text the Mac never got (Screen not drivable) later deleted from the Mac's own text.
  func testTextThatCannotReachTheMacIsNotKept() {
    engine.onEvent(.lock(true))
    input.insertText("hello")
    XCTAssertEqual(textBeforeCaret(5), "     ")
  }
}
