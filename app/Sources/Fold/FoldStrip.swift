import UIKit

/// Fold mode's function row, a MacBook's top row: close, Esc, brightness,
/// Mission Control, Spotlight, dictation, media and volume, and at the
/// end, where Touch ID sits, the Mac's displays switch and its lock. With fn
/// held it is Esc and F1 to F12.
@MainActor
final class FoldStrip: UIView {
  enum Key: Equatable {
    case close, escape, missionControl, spotlight, mic, displays, lock
    case system(ScreenWire.SystemKey)
    case function(Int)
  }

  /// A key went down or up.
  var onKey: ((Key, Bool) -> Void)?
  var functionKeys = false { didSet { if functionKeys != oldValue { rebuild() } } }

  private var buttons: [(key: Key, view: StripKey)] = []
  private var locked = false
  private var enrolled = false
  /// Built-in only or All displays, while the host can switch them.
  private var displays: ScreenWire.ExternalDisplayState?
  private var busy = false
  private var listening = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    rebuild()
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  private var keys: [Key] {
    let row: [Key] = functionKeys
      ? (1...12).map { .function($0) }
      : [.system(.brightnessDown), .system(.brightnessUp), .missionControl, .spotlight, .mic,
         .system(.previous), .system(.playPause), .system(.next),
         .system(.mute), .system(.volumeDown), .system(.volumeUp)]
    return [.close, .escape] + row + (displays?.available == true ? [.displays] : []) + (enrolled ? [.lock] : [])
  }

  private func rebuild() {
    for (_, view) in buttons { view.removeFromSuperview() }
    buttons = keys.map { key in
      let view = StripKey(key: key)
      view.addAction(UIAction { [weak self] _ in self?.onKey?(key, true) }, for: .touchDown)
      view.addAction(UIAction { [weak self] _ in self?.onKey?(key, false) },
                     for: [.touchUpInside, .touchUpOutside, .touchCancel])
      addSubview(view)
      return (key, view)
    }
    restyle()
    setNeedsLayout()
  }

  func update(locked: Bool, enrolled: Bool, busy: Bool, listening: Bool, displays: ScreenWire.ExternalDisplayState?) {
    let rebuilds = enrolled != self.enrolled || (displays?.available == true) != (self.displays?.available == true)
    (self.locked, self.enrolled, self.busy, self.listening, self.displays) = (locked, enrolled, busy, listening, displays)
    if rebuilds { rebuild() } else { restyle() }
  }

  func restyle() {
    for (key, view) in buttons {
      switch key {
      case .lock:
        view.set(symbol: locked ? "lock.open" : "lock", tint: locked ? Chrome.UI.accent : Chrome.UI.fg2)
        view.isEnabled = !busy
        view.accessibilityLabel = locked ? "Unlock Mac" : "Lock Mac"
      case .displays:
        // The Mac as it is now: every display, or the built-in one alone.
        let connected = displays?.connected ?? true
        view.set(symbol: connected ? "display.2" : "laptopcomputer", tint: connected ? Chrome.UI.fg2 : Chrome.UI.accent)
        view.isEnabled = displays?.changing != true
        view.accessibilityLabel = "Displays"
        view.accessibilityValue = connected ? "All displays" : "Built-in only"
      case .mic:
        view.set(symbol: listening ? "mic.fill" : "mic", tint: listening ? Chrome.UI.accent : Chrome.UI.fg2)
      default:
        view.restyle()
      }
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // Close and Esc are wider, as on the Mac; a gap sets close and the keys at the end apart from the row.
    let gap: CGFloat = 4, apart: CGFloat = 10
    let units = buttons.reduce(CGFloat(0)) { $0 + $1.view.units }
    let end = buttons.first { $0.key == .displays || $0.key == .lock }?.key
    let gaps = gap * CGFloat(buttons.count - 1) + apart * (end == nil ? 0 : 1)
    let u = (bounds.width - gaps - apart) / units
    var x: CGFloat = 0
    for (index, (key, view)) in buttons.enumerated() {
      if key == end { x += apart }
      let w = (u * view.units).rounded()
      let width = index == buttons.count - 1 ? bounds.width - x : w
      view.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
      x += w + gap
      if key == .close { x += apart }
    }
  }

  /// One key of the row: an SF Symbol, or a label for Esc and the F-keys.
  final class StripKey: UIControl {
    let key: Key
    private let icon = UIImageView()
    private let label = UILabel()

    var units: CGFloat {
      switch key {
      case .close, .escape: 1.4
      default: 1
      }
    }

    init(key: Key) {
      self.key = key
      super.init(frame: .zero)
      layer.cornerCurve = .continuous
      layer.cornerRadius = 7
      icon.contentMode = .center
      icon.isUserInteractionEnabled = false
      label.textAlignment = .center
      label.font = .systemFont(ofSize: 11)
      label.isUserInteractionEnabled = false
      addSubview(icon)
      addSubview(label)
      isAccessibilityElement = true
      accessibilityTraits = .button
      switch key {
      case .escape: label.text = "esc"; accessibilityLabel = "Escape"
      case .function(let n): label.text = "F\(n)"; accessibilityLabel = "F\(n)"
      default: break
      }
      restyle()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var symbol: String? {
      switch key {
      case .close: "xmark"
      case .missionControl: "rectangle.3.group"
      case .spotlight: "magnifyingglass"
      case .mic: "mic"
      case .displays: "display.2"
      case .lock: "lock"
      case .system(let k):
        switch k {
        case .brightnessDown: "sun.min"
        case .brightnessUp: "sun.max"
        case .previous: "backward.fill"
        case .playPause: "playpause.fill"
        case .next: "forward.fill"
        case .mute: "speaker.slash"
        case .volumeDown: "speaker.wave.1"
        case .volumeUp: "speaker.wave.3"
        }
      case .escape, .function: nil
      }
    }

    private var name: String? {
      switch key {
      case .close: "Close fold mode"
      case .missionControl: "Mission Control"
      case .spotlight: "Spotlight"
      case .mic: "Dictation"
      case .system(let k):
        switch k {
        case .brightnessDown: "Brightness down"
        case .brightnessUp: "Brightness up"
        case .previous: "Previous"
        case .playPause: "Play or pause"
        case .next: "Next"
        case .mute: "Mute"
        case .volumeDown: "Volume down"
        case .volumeUp: "Volume up"
        }
      default: nil
      }
    }

    func restyle() {
      if let symbol { set(symbol: symbol, tint: Chrome.UI.fg2) }
      if let name { accessibilityLabel = name }
      label.textColor = Chrome.UI.fg2
      backgroundColor = isHighlighted ? Chrome.UI.fill3 : key == .close ? Chrome.UI.fill2 : Chrome.UI.fill
    }

    func set(symbol: String, tint: UIColor) {
      icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: key == .close ? .semibold : .regular))
      icon.tintColor = tint
    }

    override var isHighlighted: Bool {
      didSet {
        guard isHighlighted != oldValue else { return }
        backgroundColor = isHighlighted ? Chrome.UI.fill3 : key == .close ? Chrome.UI.fill2 : Chrome.UI.fill
      }
    }

    override var isEnabled: Bool { didSet { alpha = isEnabled ? 1 : 0.4 } }

    override func layoutSubviews() {
      super.layoutSubviews()
      icon.frame = bounds
      label.frame = bounds
    }
  }
}
