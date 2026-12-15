import Foundation

/// The text the software keyboard reads and edits in the Screen tab.
///
/// Slide to type works from the text before the caret: the keyboard reads it
/// to decide whether a swiped word starts with a space, selects a swiped word
/// a character at a time to delete it whole, and puts a candidate in its
/// place. So the document is what the keyboard typed on the Mac since the
/// Mac's caret last moved (`typed`), after padding that stands for whatever
/// the Mac had before it (and lets a held delete repeat), then the composed
/// text (kana becoming kanji) that reaches the Mac once committed.
///
/// The Mac's caret stays at the end of `typed`: each change is sent as the
/// deletes back to where it starts and the text from there on. Offsets are
/// UTF-16 units, as the keyboard counts them.
struct ScreenKeyDocument {
  /// What the Mac is sent for one change: Delete `deletes` times, then `text`.
  struct Edit: Equatable {
    var deletes = 0
    var text = ""
  }

  static let padding = 256

  private(set) var typed: [UInt16] = []
  private var marked: [UInt16] = []
  private var markedSelection = 0..<0
  private var caret = padding..<padding
  /// What the keyboard last put in by itself (a swiped word, a prediction),
  /// the only text it may replace: a replacement anywhere else is autocorrect
  /// rewriting what was typed key by key, which stays as typed.
  private var swiped: Range<Int>?

  private var typedEnd: Int { Self.padding + typed.count }
  var length: Int { typedEnd + marked.count }

  /// Within the composed text while there is some; otherwise within `typed`.
  var selection: Range<Int> {
    marked.isEmpty ? caret : (typedEnd + markedSelection.lowerBound)..<(typedEnd + markedSelection.upperBound)
  }

  var markedRange: Range<Int>? { marked.isEmpty ? nil : typedEnd..<length }

  /// The keyboard places the caret or selects. Never into the padding: the
  /// Mac's text there is unknown, so nothing can be typed in it.
  mutating func select(_ range: Range<Int>) {
    if marked.isEmpty {
      caret = range.clamped(to: Self.padding..<typedEnd)
    } else {
      markedSelection = ((range.lowerBound - typedEnd)..<(range.upperBound - typedEnd)).clamped(to: 0..<marked.count)
    }
  }

  func text(in range: Range<Int>) -> String {
    let range = range.clamped(to: 0..<length)
    let units = range.map { i -> UInt16 in
      if i < Self.padding { return 0x20 }
      if i < typedEnd { return typed[i - Self.padding] }
      return marked[i - typedEnd]
    }
    return String(utf16CodeUnits: units, count: units.count)
  }

  /// Typing, a swiped word or a committed candidate, in place of the selection or the composed text.
  /// The keyboard's own text is more than one character: a letter tapped after a swipe arrives
  /// with the space before it (" i"), and stays as typed.
  mutating func insert(_ text: String) -> Edit {
    let range = marked.isEmpty ? caret : typedEnd..<typedEnd
    marked = []
    let edit = replace(range, with: text)
    let own = text.trimmingCharacters(in: .whitespacesAndNewlines).count > 1
    swiped = own ? (caret.lowerBound - text.utf16.count)..<caret.lowerBound : nil
    return edit
  }

  /// The keyboard puts `text` in place of `range`: a candidate for what it
  /// put in by itself, or the composed text committed. Returns nil, changing
  /// nothing, for anything else.
  mutating func replace(keyboard range: Range<Int>, with text: String) -> Edit? {
    if let markedRange, range.overlaps(markedRange) { return insert(text) }
    guard let swiped, range.lowerBound >= swiped.lowerBound, range.upperBound <= swiped.upperBound else { return nil }
    let edit = replace(range, with: text)
    self.swiped = swiped.lowerBound..<(swiped.upperBound - range.count + text.utf16.count)
    return edit
  }

  /// One Delete: the composed text's last character, the selection, or the
  /// character before the caret (in the padding, one of the Mac's own).
  mutating func deleteBackward() -> Edit {
    swiped = nil
    if !marked.isEmpty {
      let composed = String(utf16CodeUnits: marked, count: marked.count)
      marked = Array(composed.dropLast().utf16)
      markedSelection = marked.count..<marked.count
      return Edit()
    }
    guard caret.isEmpty else { return replace(caret, with: "") }
    let end = caret.lowerBound
    guard end > Self.padding else { return replace((end - 1)..<end, with: "") }
    let before = typed[..<(end - Self.padding)]
    let last = String(decoding: before, as: UTF16.self).last.map { $0.utf16.count } ?? 1
    return replace((end - last)..<end, with: "")
  }

  /// A held Delete's repeats delete from the caret, not the character the keyboard selected for each.
  mutating func collapseSelection() {
    caret = caret.upperBound..<caret.upperBound
  }

  /// Composing starts in place of the selection, at the end of `typed`, where the Mac's caret is.
  mutating func setMarked(_ text: String, selected: NSRange) -> Edit {
    var edit = Edit()
    if marked.isEmpty {
      if !caret.isEmpty { edit = replace(caret, with: "") }
      caret = typedEnd..<typedEnd
    }
    marked = Array(text.utf16)
    markedSelection = (selected.location..<(selected.location + selected.length)).clamped(to: 0..<marked.count)
    swiped = nil
    return edit
  }

  /// The composed text goes to the Mac as it stands.
  mutating func unmark() -> Edit {
    guard !marked.isEmpty else { return Edit() }
    return insert(String(utf16CodeUnits: marked, count: marked.count))
  }

  /// The Mac's caret may have moved (a click, a key, Return): nothing typed
  /// is known to be before it any more. False when there was nothing to forget.
  mutating func forgetTyped() -> Bool {
    guard !typed.isEmpty || caret != Self.padding..<Self.padding || swiped != nil else { return false }
    typed = []
    caret = Self.padding..<Self.padding
    swiped = nil
    return true
  }

  /// Puts `text` in place of `range` and returns what makes the Mac's copy
  /// match: the Mac deletes back to the range and types from there on, less
  /// what the old and new text share at the start. Deleting into the padding
  /// deletes the Mac's own text and leaves the padding as long as it was.
  private mutating func replace(_ range: Range<Int>, with text: String) -> Edit {
    let start = max(range.lowerBound, Self.padding) - Self.padding
    let after = max(range.upperBound, Self.padding) - Self.padding
    let fromPadding = Self.padding - min(range.lowerBound, Self.padding)
    let old = String(decoding: typed[start...], as: UTF16.self)
    let newTail = Array(text.utf16) + typed[after...]
    typed.replaceSubrange(start..., with: newTail)
    let end = Self.padding + start + text.utf16.count
    caret = end..<end
    let new = String(utf16CodeUnits: newTail, count: newTail.count)
    let shared = fromPadding > 0 ? 0 : zip(old, new).prefix { $0 == $1 }.count
    return Edit(deletes: fromPadding + old.count - shared, text: String(new.dropFirst(shared)))
  }
}
