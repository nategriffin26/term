import UIKit

/// The Screen's keyboard focus: the software keyboard's text and keys, and
/// every hardware key by its place on the keyboard (spec §4–§5). It is also
/// the target of the Edit row's Paste control.
///
/// The keyboard edits a `ScreenKeyDocument`, the text it typed on the Mac,
/// so slide to type spaces, deletes and corrects swiped words as in any text
/// field; every edit reaches the Mac as deletes and text.
@MainActor
final class ScreenKeyInput: UIView, UITextInput {
  weak var session: ScreenSession?
  private var document = ScreenKeyDocument()
  private let deletePacer = HeldDeletePacer()
  private let repeater = KeyRepeater()
  /// Hardware keys down, with the Mac key each went down as.
  private var down: [UIKeyboardHIDUsage: UInt16] = [:]
  private var repeating: UIKeyboardHIDUsage?

  override init(frame: CGRect) {
    super.init(frame: frame)
    alpha = 0.01
    isUserInteractionEnabled = false
    pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ScreenClipboard.pasteTypes)
    inputAssistantItem.leadingBarButtonGroups = []
    inputAssistantItem.trailingBarButtonGroups = []
    registerForTraitChanges([AppThemeTrait.self]) { (self: Self, _) in self.updateKeyboardAppearance() }
    updateKeyboardAppearance()
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  override var canBecomeFirstResponder: Bool { true }

  override func becomeFirstResponder() -> Bool {
    _ = document.forgetTyped()
    return super.becomeFirstResponder()
  }

  override func resignFirstResponder() -> Bool {
    deletePacer.reset()
    releaseHardwareKeys()
    return super.resignFirstResponder()
  }

  // MARK: Traits

  /// Autocorrection on is what lets a candidate replace a swiped word
  /// (measured on iOS 27: with it off, tapping one does nothing). What it
  /// would rewrite of text typed key by key, the document refuses.
  var autocorrectionType: UITextAutocorrectionType = .yes
  var autocapitalizationType: UITextAutocapitalizationType = .none
  var spellCheckingType: UITextSpellCheckingType = .no
  var smartQuotesType: UITextSmartQuotesType = .no
  var smartDashesType: UITextSmartDashesType = .no
  var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
  var inlinePredictionType: UITextInlinePredictionType = .no
  var keyboardType: UIKeyboardType = .default
  var keyboardAppearance: UIKeyboardAppearance = .dark
  var returnKeyType: UIReturnKeyType = .default

  private func updateKeyboardAppearance() {
    let appearance: UIKeyboardAppearance = traitCollection[AppThemeTrait.self].isDark ? .dark : .light
    guard appearance != keyboardAppearance else { return }
    keyboardAppearance = appearance
    if isFirstResponder { reloadInputViews() }
  }

  // MARK: Software keyboard

  var hasText: Bool { true }

  func insertText(_ text: String) {
    deletePacer.reset()
    guard let session else { return }
    if session.typesAsText(text) {
      send(document.insert(text))
    } else {
      // Return, Tab, or a key with a modifier held: the Mac's caret may move.
      session.type(text)
      forgetTyped()
    }
  }

  func deleteBackward() {
    guard let session else { return }
    if session.modifiers.held.isEmpty {
      deletePacer.call { [weak self] in self?.deleteOne() }
      document.collapseSelection()
    } else {
      deletePacer.call { [weak self] in self?.session?.press(MacKey.delete) }
      forgetTyped()
    }
  }

  private func deleteOne() { send(document.deleteBackward()) }

  private func send(_ edit: ScreenKeyDocument.Edit) {
    guard edit != ScreenKeyDocument.Edit() else { return }
    session?.typeKeyboardEdit(deletes: edit.deletes, text: edit.text)
  }

  /// The Mac's caret may have moved: the keyboard starts again from the
  /// padding, so a swiped word after a click has no space before it. The
  /// keyboard hears of it once the call it may be in has returned.
  func forgetTyped() {
    guard document.forgetTyped() else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      inputDelegate?.selectionWillChange(self)
      inputDelegate?.textWillChange(self)
      inputDelegate?.textDidChange(self)
      inputDelegate?.selectionDidChange(self)
    }
  }

  // MARK: Hardware keyboard

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    var rest = Set<UIPress>()
    for press in presses {
      guard let key = press.key, let session else { rest.insert(press); continue }
      if let modifier = MacKey.modifier(for: key.keyCode) {
        session.hardwareModifier(modifier, down: true)
      } else if let code = MacKey.code(for: key.keyCode) {
        down[key.keyCode] = code
        session.keyDown(code)
        // The Mac repeats only keys its own keyboard holds: a held key here repeats its key down.
        if !key.modifierFlags.contains(.command) {
          repeating = key.keyCode
          repeater.start { [weak self] in self?.session?.keyDown(code) }
        }
      } else {
        rest.insert(press)
      }
    }
    if !rest.isEmpty { super.pressesBegan(rest, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    let rest = lift(presses)
    if !rest.isEmpty { super.pressesEnded(rest, with: event) }
  }

  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    let rest = lift(presses)
    if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
  }

  /// Lets go of the Mac keys these presses held; returns the presses that were not the Mac's.
  private func lift(_ presses: Set<UIPress>) -> Set<UIPress> {
    var rest = Set<UIPress>()
    for press in presses {
      guard let key = press.key, let session else { rest.insert(press); continue }
      if let modifier = MacKey.modifier(for: key.keyCode) {
        session.hardwareModifier(modifier, down: false)
      } else if let code = down.removeValue(forKey: key.keyCode) {
        if repeating == key.keyCode { repeater.stop(); repeating = nil }
        session.keyUp(code)
        session.consumeOnce()
      } else {
        rest.insert(press)
      }
    }
    return rest
  }

  /// Focus left, or the Screen's input moves elsewhere, while keys were down: the Mac must not keep them pressed.
  func releaseHardwareKeys() {
    repeater.stop()
    repeating = nil
    for code in down.values { session?.keyUp(code) }
    down = [:]
    for modifier in [ScreenWire.Modifiers.shift, .control, .option, .command] {
      session?.hardwareModifier(modifier, down: false)
    }
  }

  // MARK: Paste control

  override func paste(itemProviders: [NSItemProvider]) {
    session?.paste(itemProviders)
  }

  // MARK: UITextInput (ScreenKeyDocument)

  var selectedTextRange: UITextRange? {
    get { TextRange(document.selection.lowerBound, document.selection.upperBound) }
    set {
      guard let r = newValue as? TextRange else { return }
      document.select(r.from.offset..<r.to.offset)
    }
  }
  var markedTextRange: UITextRange? { document.markedRange.map { TextRange($0.lowerBound, $0.upperBound) } }
  var markedTextStyle: [NSAttributedString.Key: Any]? { get { nil } set {} }
  weak var inputDelegate: UITextInputDelegate?

  var beginningOfDocument: UITextPosition { TextPosition(0) }
  var endOfDocument: UITextPosition { TextPosition(document.length) }
  var tokenizer: UITextInputTokenizer { UITextInputStringTokenizer(textInput: self) }

  func text(in range: UITextRange) -> String? {
    guard let r = range as? TextRange else { return nil }
    return document.text(in: r.from.offset..<r.to.offset)
  }

  func replace(_ range: UITextRange, withText text: String) {
    guard let r = range as? TextRange,
          let edit = document.replace(keyboard: r.from.offset..<r.to.offset, with: text) else { return }
    deletePacer.reset()
    send(edit)
  }

  func setMarkedText(_ text: String?, selectedRange: NSRange) {
    send(document.setMarked(text ?? "", selected: selectedRange))
  }

  func unmarkText() {
    deletePacer.reset()
    send(document.unmark())
  }

  func textRange(from: UITextPosition, to: UITextPosition) -> UITextRange? {
    guard let a = from as? TextPosition, let b = to as? TextPosition else { return nil }
    return TextRange(a.offset, b.offset)
  }

  func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
    guard let p = position as? TextPosition else { return nil }
    let n = p.offset + offset
    return n >= 0 && n <= document.length ? TextPosition(n) : nil
  }

  func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
    self.position(from: position, offset: direction == .left || direction == .up ? -offset : offset)
  }

  func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
    let a = (position as? TextPosition)?.offset ?? 0, b = (other as? TextPosition)?.offset ?? 0
    return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
  }

  func offset(from: UITextPosition, to: UITextPosition) -> Int {
    ((to as? TextPosition)?.offset ?? 0) - ((from as? TextPosition)?.offset ?? 0)
  }

  func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
    guard let r = range as? TextRange else { return nil }
    return direction == .left || direction == .up ? r.from : r.to
  }

  func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
    guard let p = position as? TextPosition else { return nil }
    return TextRange(p.offset, p.offset)
  }

  func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .leftToRight }
  func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

  func firstRect(for range: UITextRange) -> CGRect { caretRect(for: endOfDocument) }
  func caretRect(for position: UITextPosition) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }
  func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
  func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }
  func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }
  func characterRange(at point: CGPoint) -> UITextRange? { nil }
}
