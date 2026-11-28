import UIKit

/// Fold mode's lower half: a Mac keyboard that is also a trackpad
/// (FoldKeySurface), the function row above it and the Trackpad switch
/// under it. Keys look like Term's own: flat, tinted with the theme's text
/// colour on its ground.
@MainActor
final class FoldDeck: UIView {
  let session: ScreenSession
  /// The close button in the function row.
  var onClose: (() -> Void)?
  /// Something to say over the picture for a moment.
  var onNotice: ((String) -> Void)?
  /// The function row's mic: Term's own dictation into the Mac.
  var onDictation: ((_ down: Bool) -> Void)?

  private let strip = FoldStrip()
  private let keysView = KeysView()
  private let keyFaces = UIView()
  private let pad = UIView()
  private let padSwitch = UIButton(type: .system)
  private var caps: [String: FoldKeyCap] = [:]
  private var keyViews: [String: FoldKeyView] = [:]
  private var surface = FoldKeySurface()
  private var phaser = ScrollPhaser()
  private var ticker: CADisplayLink?
  /// Modifier keys under a finger: whether anything used them before they lift.
  private var heldModifiers: [Int: (modifier: ScreenWire.Modifiers, used: Bool)] = [:]
  private var touchIDs: [ObjectIdentifier: Int] = [:]
  private var nextTouchID = 0
  private var capsLock = false
  private var geometry = Geometry()

  private struct Geometry {
    var strip = CGRect.zero
    var keys = CGRect.zero
    var bar = CGRect.zero
    var pitch: CGFloat = 0
    var keyHeight: CGFloat = 0
  }

  init(session: ScreenSession) {
    self.session = session
    super.init(frame: .zero)
    isMultipleTouchEnabled = true
    strip.onKey = { [weak self] key, down in self?.stripKey(key, down: down) }
    addSubview(strip)
    pad.isHidden = true
    pad.isUserInteractionEnabled = false
    pad.layer.cornerCurve = .continuous
    pad.layer.cornerRadius = Chrome.Radius.tile
    addSubview(pad)
    keysView.isMultipleTouchEnabled = true
    keysView.deck = self
    addSubview(keysView)
    // The keys' faces fade for pointing and the trackpad; the view under them keeps taking touches.
    keyFaces.isUserInteractionEnabled = false
    keysView.addSubview(keyFaces)
    for row in FoldKeyCap.rows {
      for cap in row {
        caps[cap.id] = cap
        let view = FoldKeyView(cap: cap)
        keyViews[cap.id] = view
        keyFaces.addSubview(view)
      }
    }
    var switchConfig = UIButton.Configuration.plain()
    switchConfig.cornerStyle = .capsule
    switchConfig.imagePadding = Chrome.Space.s
    padSwitch.configuration = switchConfig
    padSwitch.addAction(UIAction { [weak self] _ in self?.togglePad() }, for: .touchUpInside)
    addSubview(padSwitch)
    style()
    registerForTraitChanges([AppThemeTrait.self]) { (self: Self, _) in self.style() }
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  private func style() {
    pad.backgroundColor = Chrome.UI.fill2
    var config = padSwitch.configuration ?? .plain()
    config.background.backgroundColor = Chrome.UI.fill
    config.baseForegroundColor = Chrome.UI.fg2
    config.image = UIImage(systemName: surface.padMode ? "keyboard" : "cursorarrow",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
    var title = AttributedString(surface.padMode ? "Keyboard" : "Trackpad")
    title.font = Chrome.uiFont(.body, .medium)
    config.attributedTitle = title
    padSwitch.configuration = config
    for view in keyViews.values { view.restyle() }
    strip.restyle()
  }

  // MARK: Layout

  override func layoutSubviews() {
    super.layoutSubviews()
    // The lab's keys-first layout: a 32 pt function row, five rows of keys,
    // a 44 pt Trackpad switch, all clear of the home indicator.
    let usable = bounds.height - safeAreaInsets.bottom - 4
    let side: CGFloat = 6
    var g = Geometry()
    g.strip = CGRect(x: side, y: 4, width: bounds.width - 2 * side, height: 32)
    let keysTop = g.strip.maxY + 6
    let barHeight: CGFloat = 44
    g.pitch = max(((usable - keysTop - barHeight - 10) / 5).rounded(.down), 0)
    g.keyHeight = max(g.pitch - 6, 0)
    g.keys = CGRect(x: side, y: keysTop, width: bounds.width - 2 * side, height: g.pitch * 5)
    g.bar = CGRect(x: side, y: g.keys.maxY + 4, width: bounds.width - 2 * side, height: barHeight)
    geometry = g
    strip.frame = g.strip
    keysView.frame = CGRect(x: 0, y: g.keys.minY, width: bounds.width, height: g.keys.height)
    keyFaces.frame = keysView.bounds
    pad.frame = CGRect(x: g.keys.minX, y: g.keys.minY, width: g.keys.width, height: max(g.keys.height - 6, 0))
    padSwitch.frame = g.bar
    layoutKeys()
  }

  private func layoutKeys() {
    let width = geometry.keys.width, gap: CGFloat = 5, h = geometry.keyHeight
    for (r, row) in FoldKeyCap.rows.enumerated() {
      // Up, down and right sit inside the left arrow's three-unit block.
      let placed = row.filter { $0.arrow == nil || $0.arrow == .left }
      let units = placed.reduce(0) { $0 + $1.width }
      let u = (width - gap * CGFloat(placed.count - 1)) / units
      var x = geometry.keys.minX
      let y = CGFloat(r) * geometry.pitch
      for cap in placed {
        guard let view = keyViews[cap.id] else { continue }
        let w = (u * cap.width).rounded(.toNearestOrEven)
        if cap.arrow == .left {
          let column = ((w - 2 * gap) / 3).rounded(.down), half = ((h - 3) / 2).rounded(.down)
          view.frame = CGRect(x: x, y: y + h - half, width: column, height: half)
          keyViews["up"]?.frame = CGRect(x: x + column + gap, y: y, width: column, height: half)
          keyViews["down"]?.frame = CGRect(x: x + column + gap, y: y + h - half, width: column, height: half)
          keyViews["right"]?.frame = CGRect(x: x + 2 * (column + gap), y: y + h - half, width: column, height: half)
        } else {
          view.frame = CGRect(x: x, y: y, width: w, height: h)
        }
        x += w + gap
      }
    }
  }

  /// The key a touch at `point` (in the keys view) lands on: the nearest one
  /// in its row, so the gaps between keys belong to a key too.
  private func cap(at point: CGPoint) -> FoldKeyCap? {
    guard geometry.pitch > 0 else { return nil }
    let row = min(max(Int(point.y / geometry.pitch), 0), FoldKeyCap.rows.count - 1)
    let inRow = FoldKeyCap.rows[row].compactMap { cap in keyViews[cap.id].map { (cap, $0.frame) } }
    return inRow.min { a, b in distance(point, a.1) < distance(point, b.1) }?.0
  }

  private func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
    hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
  }

  // MARK: Touches

  fileprivate func touchesBegan(_ touches: Set<UITouch>) {
    let now = CACurrentMediaTime()
    for touch in touches {
      let id = nextTouchID
      nextTouchID += 1
      touchIDs[ObjectIdentifier(touch)] = id
      let p = touch.location(in: keysView)
      let cap = surface.padMode ? nil : cap(at: p)
      if let cap, let modifier = cap.modifier {
        modifierDown(modifier, touch: id, cap: cap)
        continue
      }
      perform(surface.began(id, key: cap.map(\.surfaceKey), at: p, time: now))
    }
    startTicker()
  }

  fileprivate func touchesMoved(_ touches: Set<UITouch>) {
    let now = CACurrentMediaTime()
    for touch in touches {
      guard let id = touchIDs[ObjectIdentifier(touch)], heldModifiers[id] == nil else { continue }
      perform(surface.moved(id, to: touch.location(in: keysView), time: now))
    }
  }

  fileprivate func touchesEnded(_ touches: Set<UITouch>, cancelled: Bool) {
    let now = CACurrentMediaTime()
    for touch in touches {
      guard let id = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
      if heldModifiers[id] != nil {
        modifierUp(touch: id, cancelled: cancelled)
        continue
      }
      perform(cancelled ? surface.cancelled(id) : surface.ended(id, at: touch.location(in: keysView), time: now))
    }
  }

  private func startTicker() {
    guard ticker == nil else { return }
    let link = CADisplayLink(target: TickTarget(self), selector: #selector(TickTarget.fire(_:)))
    link.add(to: .main, forMode: .common)
    ticker = link
  }

  fileprivate func tick(_ link: CADisplayLink) {
    perform(surface.tick(time: CACurrentMediaTime()))
    if phaser.inMomentum { session.scroll(phaser.tick(link.targetTimestamp - link.timestamp)) }
    if touchIDs.isEmpty, !phaser.inMomentum {
      link.invalidate()
      ticker = nil
    }
  }

  // MARK: What touches do

  private func perform(_ actions: [FoldKeySurface.Action]) {
    for action in actions {
      switch action {
      case .pressed(let id, let down):
        keyViews[id]?.isDown = down
      case .type(let id):
        type(id)
      case .keyDown(let id):
        if let code = caps[id]?.code { session.keyDown(code) }
        useModifiers()
      case .keyUp(let id):
        if let code = caps[id]?.code { session.keyUp(code) }
        // The held key's last repeat is done: modifiers held for one key let go.
        session.consumeOnce()
      case .point(let travel):
        movePointer(by: travel)
      case .pointing(let on):
        UIView.animate(withDuration: 0.15) { self.keyFaces.alpha = self.surface.padMode ? 0 : on ? 0.35 : 1 }
      case .click(let count):
        session.click(.left, at: session.pointer, clicks: count)
        useModifiers()
        Haptics.keyDown()
      case .rightClick:
        session.click(.right, at: session.pointer)
        useModifiers()
        Haptics.keyDown()
      case .drag(let down):
        if down {
          session.pressButton(.left, at: session.pointer)
          useModifiers()
          Haptics.firm()
        } else {
          session.releaseHeldButton()
        }
      case .scroll(let travel):
        if phaser.inMomentum { session.scroll(phaser.interrupt()) }
        let scale = session.viewport?.scale ?? 1
        session.scroll(phaser.move(CGVector(dx: travel.dx / scale, dy: travel.dy / scale)))
      case .scrollEnded(let velocity):
        let scale = session.viewport?.scale ?? 1
        session.scroll(phaser.lift(velocity: CGVector(dx: velocity.dx / scale, dy: velocity.dy / scale)))
        if phaser.inMomentum { startTicker() }
      case .swipe(let direction):
        // Mission Control, App Windows and the spaces; a swipe right moves a space left, as on a trackpad.
        let code = switch direction {
        case .up: MacKey.upArrow
        case .down: MacKey.downArrow
        case .left: MacKey.rightArrow
        case .right: MacKey.leftArrow
        }
        session.press(code, with: .control, consume: false)
        Haptics.keyDown()
      }
    }
    refreshModifiers()
  }

  private func type(_ id: String) {
    guard let cap = caps[id] else { return }
    if id == "caps" {
      capsLock.toggle()
      Haptics.keyDown()
      return
    }
    guard let code = cap.code else { return }
    // Caps Lock capitalises letters only, as on the Mac.
    let extra: ScreenWire.Modifiers = capsLock && cap.isLetter ? .shift : []
    session.press(code, with: extra)
    useModifiers()
    Haptics.keyDown()
  }

  private func movePointer(by travel: CGVector) {
    guard let viewport = session.viewport else { return }
    let move = viewport.pointerTravel(travel, speed: session.settings.trackingSpeed)
    let frames = session.shownDisplays.map(\.frame.cg)
    let target = CGPoint(x: session.pointer.x + move.dx, y: session.pointer.y + move.dy)
    session.movePointer(to: ScreenArrangement.clamp(target, to: frames))
    session.surface?.pointerMoved()
  }

  // MARK: Modifiers: held under a finger, or tapped to hold for the next key

  private func modifierDown(_ modifier: ScreenWire.Modifiers, touch: Int, cap: FoldKeyCap) {
    heldModifiers[touch] = (modifier, false)
    keyViews[cap.id]?.isDown = true
    session.hardwareModifier(modifier, down: true)
    Haptics.keyDown()
    refreshModifiers()
  }

  private func modifierUp(touch: Int, cancelled: Bool) {
    guard let held = heldModifiers.removeValue(forKey: touch) else { return }
    // Another finger may still hold the same modifier (both ⌘ keys).
    guard !heldModifiers.values.contains(where: { $0.modifier == held.modifier }) else { return }
    for cap in caps.values where cap.modifier == held.modifier { keyViews[cap.id]?.isDown = false }
    session.hardwareModifier(held.modifier, down: false)
    // Tapped alone: it holds for the next key, a second tap locks it, a tap on a locked one lets go.
    if !held.used, !cancelled { session.tapModifier(held.modifier) }
    refreshModifiers()
  }

  /// A key, click or drag happened: the modifiers under fingers were used.
  private func useModifiers() {
    for (id, held) in heldModifiers { heldModifiers[id] = (held.modifier, true) }
  }

  private func refreshModifiers() {
    let latch = session.modifiers
    for cap in caps.values {
      guard let view = keyViews[cap.id] else { continue }
      if let modifier = cap.modifier {
        view.latch = latch.state(modifier) == .locked ? .locked : latch.held.contains(modifier) ? .once : .off
      } else if cap.id == "caps" {
        view.latch = capsLock ? .locked : .off
      }
    }
    strip.functionKeys = latch.held.contains(.function)
  }

  /// Fold mode rising (0 to 1): the rows arrive one after another, the
  /// function row nearest the fold first, the Trackpad switch last.
  func rise(_ p: CGFloat) {
    let rows: [[UIView]] = [[strip]]
      + FoldKeyCap.rows.map { row in row.compactMap { keyViews[$0.id] } }
      + [[padSwitch]]
    for (index, views) in rows.enumerated() {
      let local = min(max((p - 0.06 * CGFloat(index)) / 0.64, 0), 1)
      for view in views {
        view.alpha = local
        view.transform = local >= 1 ? .identity : CGAffineTransform(translationX: 0, y: (1 - local) * 26)
      }
    }
    pad.transform = p < 1 ? CGAffineTransform(translationX: 0, y: (1 - p) * 26) : .identity
  }

  // MARK: Trackpad switch

  private func togglePad() {
    perform(surface.reset())
    surface.padMode.toggle()
    Haptics.selection()
    pad.isHidden = false
    pad.alpha = surface.padMode ? 0 : 1
    UIView.animate(withDuration: 0.18) {
      self.pad.alpha = self.surface.padMode ? 1 : 0
      self.keyFaces.alpha = self.surface.padMode ? 0 : 1
    }
    style()
  }

  /// Fold mode went: every key and button held lets the Mac go.
  func releaseAll() {
    perform(surface.reset())
    for id in heldModifiers.keys { modifierUp(touch: id, cancelled: true) }
    touchIDs = [:]
    if phaser.inMomentum { session.scroll(phaser.interrupt()) }
  }

  // MARK: Function row

  private func stripKey(_ key: FoldStrip.Key, down: Bool) {
    // A row key pressed with a modifier held uses it: fn held for F1 stays held, not latched.
    if down, key != .close, key != .mic { useModifiers() }
    switch key {
    case .close:
      if !down { onClose?() }
    case .mic:
      onDictation?(down)
    case .escape:
      if down { session.press(MacKey.escape); Haptics.keyDown() }
    case .missionControl:
      if down { session.press(MacKey.upArrow, with: .control, consume: false); Haptics.keyDown() }
    case .spotlight:
      if down { session.press(MacKey.space, with: .command, consume: false); Haptics.keyDown() }
    case .system(let systemKey):
      session.systemKey(systemKey, down: down)
      if down { Haptics.keyDown() }
    case .function(let n):
      if down { session.press(MacKey.functionKeys[n - 1]); Haptics.keyDown() }
    case .lock:
      if !down { lockKey() }
    case .displays:
      // Built-in only ⇄ All displays; the key shows which once the host says so.
      if !down, let state = session.externalDisplays {
        session.setExternalDisplays(connected: !state.connected)
        Haptics.selection()
      }
    }
    refreshModifiers()
  }

  /// The row's lock key: unlocks a locked Mac after Face ID, otherwise locks it.
  private func lockKey() {
    let unlock = MacUnlock.shared
    guard unlock.isEnrolled, !unlock.busy else { return }
    let locked = session.locked
    Task { @MainActor [weak self] in
      let failure = locked ? await unlock.wake() : await unlock.lock()
      guard let self else { return }
      if let failure { onNotice?(failure) }
      update()
    }
    update()
  }

  /// The function row follows the session: the Mac locked or not, dictation listening.
  func update(listening: Bool = false) {
    strip.update(locked: session.locked, enrolled: MacUnlock.shared.isEnrolled,
                 busy: MacUnlock.shared.busy, listening: listening, displays: session.externalDisplays)
    refreshModifiers()
  }

  /// Touches on the keys go to the deck, which reads them as typing and pointing.
  private final class KeysView: UIView {
    weak var deck: FoldDeck?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { deck?.touchesBegan(touches) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { deck?.touchesMoved(touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { deck?.touchesEnded(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { deck?.touchesEnded(touches, cancelled: true) }
  }

  /// The ticker's target, so the display link never keeps the deck alive.
  private final class TickTarget: NSObject {
    weak var deck: FoldDeck?
    init(_ deck: FoldDeck) { self.deck = deck }
    @MainActor @objc func fire(_ link: CADisplayLink) {
      guard let deck else { link.invalidate(); return }
      deck.tick(link)
    }
  }
}

/// One key of fold mode's Mac keyboard (US MacBook layout).
struct FoldKeyCap {
  let id: String
  /// The legend: a character, a glyph like ⌘, or empty for the space bar.
  let label: String
  /// The legend above it on two-legend keys.
  var shifted: String?
  /// An SF Symbol instead of a label.
  var symbol: String?
  /// Width in key units; the left arrow's three hold the whole arrow block.
  var width: CGFloat = 1
  var modifier: ScreenWire.Modifiers?
  var code: UInt16?
  var repeats = false
  var arrow: Arrow?

  enum Arrow { case left, up, down, right }

  var isLetter: Bool { label.count == 1 && label.first?.isLetter == true }

  var surfaceKey: FoldKeySurface.Key {
    FoldKeySurface.Key(id: id, repeats: repeats, pointsWhenHeld: id == "space")
  }

  private static func char(_ c: String, _ shifted: String? = nil) -> FoldKeyCap {
    FoldKeyCap(id: c.lowercased(), label: c, shifted: shifted, code: MacKey.code(for: Character(c.lowercased()))?.code)
  }

  static let rows: [[FoldKeyCap]] = [
    [char("`", "~"), char("1", "!"), char("2", "@"), char("3", "#"), char("4", "$"), char("5", "%"), char("6", "^"),
     char("7", "&"), char("8", "*"), char("9", "("), char("0", ")"), char("-", "_"), char("=", "+"),
     FoldKeyCap(id: "delete", label: "", symbol: "delete.left", width: 1.5, code: MacKey.delete, repeats: true)],
    [FoldKeyCap(id: "tab", label: "", symbol: "arrow.right.to.line", width: 1.5, code: MacKey.tab)]
      + "QWERTYUIOP".map { char(String($0)) } + [char("[", "{"), char("]", "}"), char("\\", "|")],
    [FoldKeyCap(id: "caps", label: "", symbol: "capslock", width: 1.75)]
      + "ASDFGHJKL".map { char(String($0)) } + [char(";", ":"), char("'", "\""),
     FoldKeyCap(id: "return", label: "", symbol: "return", width: 1.75, code: MacKey.returnKey)],
    [FoldKeyCap(id: "shift", label: "", symbol: "shift", width: 2.25, modifier: .shift)]
      + "ZXCVBNM".map { char(String($0)) } + [char(",", "<"), char(".", ">"), char("/", "?"),
     FoldKeyCap(id: "shift2", label: "", symbol: "shift", width: 2.25, modifier: .shift)],
    [FoldKeyCap(id: "fn", label: "", symbol: "globe", modifier: .function),
     FoldKeyCap(id: "control", label: "⌃", modifier: .control),
     FoldKeyCap(id: "option", label: "⌥", modifier: .option),
     FoldKeyCap(id: "command", label: "⌘", width: 1.25, modifier: .command),
     FoldKeyCap(id: "space", label: "", width: 5, code: MacKey.space),
     FoldKeyCap(id: "command2", label: "⌘", width: 1.25, modifier: .command),
     FoldKeyCap(id: "option2", label: "⌥", modifier: .option),
     FoldKeyCap(id: "left", label: "", symbol: "arrowtriangle.left.fill", width: 3, code: MacKey.leftArrow, repeats: true, arrow: .left),
     FoldKeyCap(id: "up", label: "", symbol: "arrowtriangle.up.fill", code: MacKey.upArrow, repeats: true, arrow: .up),
     FoldKeyCap(id: "down", label: "", symbol: "arrowtriangle.down.fill", code: MacKey.downArrow, repeats: true, arrow: .down),
     FoldKeyCap(id: "right", label: "", symbol: "arrowtriangle.right.fill", code: MacKey.rightArrow, repeats: true, arrow: .right)],
  ]
}

/// A key's face: flat, tinted with the theme's text colour.
@MainActor
final class FoldKeyView: UIView {
  enum Latch { case off, once, locked }

  let cap: FoldKeyCap
  var isDown = false { didSet { if isDown != oldValue { restyle(animated: true) } } }
  var latch = Latch.off { didSet { if latch != oldValue { restyle() } } }
  private let label = UILabel()
  private let upper = UILabel()
  private let icon = UIImageView()
  private let underline = UIView()

  init(cap: FoldKeyCap) {
    self.cap = cap
    super.init(frame: .zero)
    layer.cornerCurve = .continuous
    label.textAlignment = .center
    upper.textAlignment = .center
    icon.contentMode = .center
    addSubview(upper)
    addSubview(label)
    addSubview(icon)
    addSubview(underline)
    if let symbol = cap.symbol {
      let size: CGFloat = cap.arrow == nil ? 16 : 10
      icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .regular))
    }
    label.text = cap.label
    upper.text = cap.shifted
    restyle()
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  func restyle(animated: Bool = false) {
    let special = cap.modifier != nil || cap.symbol != nil
    let locked = latch == .locked
    let ink = locked ? Chrome.UI.onAccent : latch == .once ? Chrome.UI.accent : special ? Chrome.UI.fg2 : Chrome.UI.fg
    let fill = locked ? Chrome.UI.accent : isDown ? Chrome.UI.fill3 : Chrome.UI.fill2
    label.font = .systemFont(ofSize: cap.shifted != nil ? 15 : special ? 17 : 18)
    upper.font = .systemFont(ofSize: 11)
    label.textColor = ink
    upper.textColor = locked ? ink : Chrome.UI.fg2
    icon.tintColor = ink
    underline.backgroundColor = Chrome.UI.accent
    underline.isHidden = latch != .once
    let changes = {
      self.backgroundColor = fill
      self.transform = self.isDown ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
    }
    if animated && !isDown { UIView.animate(withDuration: 0.12, animations: changes) } else { changes() }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.cornerRadius = bounds.height > 44 ? 10 : 6
    icon.frame = bounds
    if cap.shifted != nil {
      upper.frame = CGRect(x: 0, y: bounds.midY - 17, width: bounds.width, height: 14)
      label.frame = CGRect(x: 0, y: bounds.midY - 2, width: bounds.width, height: 18)
    } else {
      label.frame = bounds
    }
    underline.frame = CGRect(x: bounds.width * 0.3, y: bounds.height - 5, width: bounds.width * 0.4, height: 2)
    underline.layer.cornerRadius = 1
  }
}
