import XCTest
@testable import Term

/// The software keyboard's document in the Screen tab, driven with the calls
/// the iOS 27 keyboard was measured making for slide to type, and what the
/// Mac is sent for each.
final class ScreenKeyDocumentTests: XCTestCase {
  private let p = ScreenKeyDocument.padding
  private typealias Edit = ScreenKeyDocument.Edit

  private func before(_ doc: ScreenKeyDocument, _ count: Int) -> String {
    let end = doc.selection.lowerBound
    return doc.text(in: (end - count)..<end)
  }

  /// The keyboard deletes a swiped word one selected character at a time.
  private func deleteWord(_ doc: inout ScreenKeyDocument, _ length: Int) -> [Edit] {
    (0..<length).map { _ in
      let end = doc.selection.upperBound
      doc.select((end - 1)..<end)
      return doc.deleteBackward()
    }
  }

  // Bug: swiped words running together, or the keyboard deciding on a space before one from text the Mac never got.
  func testSwipedWordsReadAsTypedSoTheKeyboardSpacesThem() {
    var doc = ScreenKeyDocument()
    XCTAssertEqual(before(doc, 1), " ", "nothing typed yet: no space goes before the first word")
    XCTAssertEqual(doc.insert("hello"), Edit(text: "hello"))
    XCTAssertEqual(before(doc, 5), "hello", "the next swipe sees a word before the caret and starts with a space")
    XCTAssertEqual(doc.insert(" world"), Edit(text: " world"))
    XCTAssertEqual(before(doc, 11), "hello world")
  }

  // Bug: Delete after a swipe removing one character on the Mac while the keyboard removed the word.
  func testDeletingASwipedWordDeletesEachOfItsCharacters() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("hello")
    _ = doc.insert(" world")
    XCTAssertEqual(deleteWord(&doc, 5), Array(repeating: Edit(deletes: 1), count: 5))
    XCTAssertEqual(before(doc, 6), "hello ")
    XCTAssertEqual(doc.insert("there"), Edit(text: "there"), "no second space")
  }

  // Bug: a candidate for the swiped word typed after it, or the whole word deleted and retyped for one letter.
  func testACandidateReplacesTheSwipedWordWithTheFewestKeys() throws {
    var doc = ScreenKeyDocument()
    _ = doc.insert("go")
    _ = doc.insert(" to")
    let word = (p + 3)..<(p + 5)
    XCTAssertEqual(doc.replace(keyboard: word, with: "top"), Edit(text: "p"))
    XCTAssertEqual(doc.replace(keyboard: word.lowerBound..<(word.lowerBound + 3), with: "too"), Edit(deletes: 1, text: "o"),
                   "a second candidate for the same word")
    XCTAssertEqual(doc.replace(keyboard: word.lowerBound..<(word.lowerBound + 3), with: "tip"), Edit(deletes: 2, text: "ip"))
    XCTAssertEqual(doc.insert(" "), Edit(text: " "))
    XCTAssertEqual(before(doc, 7), "go tip ")
  }

  // Bug: autocorrect rewriting text typed key by key on the Mac, alone or with a swiped word before it.
  func testAutocorrectOfTappedTextIsRefused() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("ten")
    for key in [" ", "q", "e", "t", "t"] { _ = doc.insert(key) }
    XCTAssertNil(doc.replace(keyboard: (p + 4)..<(p + 8), with: "wett"), "the tapped word")
    XCTAssertNil(doc.replace(keyboard: p..<(p + 8), with: "the wetter"), "the swiped word and the tapped one")
    XCTAssertEqual(doc.insert(" "), Edit(text: " "))
    XCTAssertEqual(before(doc, 9), "ten qett ")
  }

  // Bug: a letter tapped after a swipe (the keyboard puts in " i") counted as the keyboard's own, so autocorrect
  // could rewrite it ("i" to "I") on the Mac.
  func testALetterTappedAfterASwipeIsNotTheKeyboardsOwn() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("to")
    _ = doc.insert(" i")
    XCTAssertNil(doc.replace(keyboard: (p + 3)..<(p + 4), with: "I"))
  }

  // Bug: a held delete stopping once the typed text is gone, or deleting nothing on the Mac past it.
  func testDeletingPastTheTypedTextDeletesTheMacsOwn() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("ab")
    XCTAssertEqual(doc.deleteBackward(), Edit(deletes: 1))
    XCTAssertEqual(doc.deleteBackward(), Edit(deletes: 1))
    for _ in 0..<300 { XCTAssertEqual(doc.deleteBackward(), Edit(deletes: 1)) }
    XCTAssertEqual(doc.length, p, "the padding stays, so the keyboard keeps repeating")
  }

  // Bug: an emoji taking several Deletes on the Mac (it is many UTF-16 units), or part of it left in the document.
  func testDeleteRemovesAWholeCharacter() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("a")
    _ = doc.insert("👨‍👩‍👧‍👦")
    XCTAssertEqual(doc.deleteBackward(), Edit(deletes: 1))
    XCTAssertEqual(before(doc, 1), "a")
  }

  // Bug: text typed after moving the caret (the space bar's trackpad) landing at the end on the Mac.
  func testTypingWithTheCaretMovedBackRetypesWhatFollows() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("hello")
    doc.select((p + 1)..<(p + 1))
    XCTAssertEqual(doc.insert("x"), Edit(deletes: 4, text: "xello"))
    XCTAssertEqual(doc.text(in: p..<doc.length), "hxello")
    XCTAssertEqual(doc.deleteBackward(), Edit(deletes: 5, text: "ello"))
  }

  // Bug: the caret moved into the padding, where typing would delete the Mac's unknown text to get there.
  func testTheCaretNeverEntersThePadding() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("hi")
    doc.select(0..<1)
    XCTAssertEqual(doc.selection, p..<p)
    XCTAssertEqual(doc.insert("x"), Edit(deletes: 2, text: "xhi"))
  }

  // Bug: composed text (kana becoming kanji) sent before it is committed, or committed twice.
  func testComposedTextReachesTheMacOnceCommitted() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("a")
    XCTAssertEqual(doc.setMarked("か", selected: NSRange(location: 1, length: 0)), Edit())
    XCTAssertEqual(doc.setMarked("かん", selected: NSRange(location: 2, length: 0)), Edit())
    XCTAssertEqual(doc.markedRange, (p + 1)..<(p + 3))
    XCTAssertEqual(doc.selection, (p + 3)..<(p + 3))
    XCTAssertEqual(doc.setMarked("漢", selected: NSRange(location: 1, length: 0)), Edit())
    XCTAssertEqual(doc.unmark(), Edit(text: "漢"))
    XCTAssertEqual(doc.unmark(), Edit())
    XCTAssertEqual(before(doc, 2), "a漢")

    _ = doc.setMarked("じ", selected: NSRange(location: 1, length: 0))
    XCTAssertEqual(doc.replace(keyboard: doc.markedRange!, with: "字"), Edit(text: "字"), "committed by replacing it")
    XCTAssertNil(doc.markedRange)
    _ = doc.setMarked("ほ", selected: NSRange(location: 1, length: 0))
    XCTAssertEqual(doc.insert("本"), Edit(text: "本"), "committed by typing over it")
    XCTAssertEqual(before(doc, 4), "a漢字本")
  }

  // Bug: after a click elsewhere the keyboard still reading the old words, spacing or deleting by them.
  func testForgettingLeavesOnlyPadding() {
    var doc = ScreenKeyDocument()
    _ = doc.insert("hello")
    XCTAssertTrue(doc.forgetTyped())
    XCTAssertFalse(doc.forgetTyped(), "nothing left to forget")
    XCTAssertEqual(doc.length, p)
    XCTAssertEqual(before(doc, 1), " ")
    XCTAssertNil(doc.replace(keyboard: (p - 5)..<p, with: "help"))
  }
}
