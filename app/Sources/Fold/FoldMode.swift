import SwiftUI
import UIKit

/// Fold mode: with the Duo folded like a laptop, the window becomes a small
/// MacBook, the Mac's screen above the fold and its keyboard and trackpad
/// below. It sits in a window of its own over everything else in the scene,
/// so it comes up from any tab, menu or sheet, and Term underneath stays as
/// it was until fold mode goes.
@MainActor
final class FoldMode {
  private weak var space: SpaceController?
  private var window: UIWindow?
  private var controller: FoldModeController?
  /// The terminal had the keyboard when fold mode came in; it gets it back when fold mode goes.
  private var restoresFocus = false
  private(set) var isShown = false

  init(space: SpaceController) {
    self.space = space
  }

  func setShown(_ shown: Bool) {
    guard shown != isShown else { return }
    isShown = shown
    if shown { show() } else { hide() }
  }

  private func show() {
    guard let space, let scene = space.view.window?.windowScene else { return }
    let controller = controller ?? FoldModeController(session: space.menu.screen)
    controller.onClose = { [weak space] in space?.closeFoldMode() }
    self.controller = controller
    if window == nil {
      let terminal = space.focusedTab?.view
      restoresFocus = terminal?.isFirstResponder == true
      // The phone's keyboard goes down as the Mac's comes up.
      terminal?.resignFirstResponder()
      // Term itself steps back as fold mode rises, and forward as it goes.
      controller.term = space.view.window
      let window = UIWindow(windowScene: scene)
      window.windowLevel = .normal + 1
      window.rootViewController = controller
      self.window = window
    }
    space.menu.foldMode = true
    window?.makeKeyAndVisible()
    DiagnosticLog.record(.scene, "fold-mode-shown", "focus=\(restoresFocus)")
    controller.transition(entering: true) {}
  }

  private func hide() {
    guard let controller else { return }
    controller.transition(entering: false) { [weak self] in
      guard let self, !isShown else { return }
      // Off screen: the Mac's input lets go and the Screen tab has the picture back.
      controller.releaseAll()
      space?.menu.foldMode = false
      window?.isHidden = true
      window = nil
      self.controller = nil
      space?.view.window?.makeKey()
      if restoresFocus { space?.focusedTab?.view.becomeFirstResponder() }
      restoresFocus = false
      DiagnosticLog.record(.scene, "fold-mode-hidden")
    }
  }
}

/// Fold mode's screen: the Mac's picture above the fold, the keys and
/// trackpad below it, on Term's ground.
@MainActor
final class FoldModeController: UIViewController {
  let session: ScreenSession
  var onClose: (() -> Void)?
  /// Term's own window, under fold mode's: it steps back and fades as fold
  /// mode rises, and comes forward as it goes; at rest it is as it was.
  weak var term: UIView?
  private let ground = UIView()
  /// The upper half's picture, its top corners following the display's.
  private let pictureFrame = UIView()
  private lazy var picture = UIHostingController(rootView: ScreenTab(session: session, role: .fold))
  /// The lower half: the Mac's keyboard and trackpad.
  private lazy var deck = FoldDeck(session: session)
  private let notice = UILabel()
  private var noticeTimer: Timer?
  private var loggedLayout = ""
  /// Dictation started from the mic key, and when: held past `holdToTalk`, lifting stops it.
  private var micDown: CFTimeInterval?
  private var listening = false

  /// 0 is Term alone, 1 fold mode.
  private var progress: CGFloat = 0
  private var motion: Motion?
  private var link: CADisplayLink?

  private struct Motion {
    let from: CGFloat, to: CGFloat
    let start: CFTimeInterval, duration: CFTimeInterval
    let done: () -> Void
  }

  /// The picture's distance from the edges of its half.
  private static let inset = Chrome.Space.s
  private static let holdToTalk: CFTimeInterval = 0.5

  init(session: ScreenSession) {
    self.session = session
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  override var prefersStatusBarHidden: Bool { true }
  override var prefersHomeIndicatorAutoHidden: Bool { true }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    view.addSubview(ground)
    pictureFrame.clipsToBounds = true
    pictureFrame.cornerConfiguration = .uniformEdges(topRadius: .containerConcentric(minimum: 12), bottomRadius: 12)
    addChild(picture)
    picture.view.backgroundColor = .clear
    pictureFrame.addSubview(picture.view)
    picture.didMove(toParent: self)
    view.addSubview(pictureFrame)
    deck.onClose = { [weak self] in self?.onClose?() }
    deck.onNotice = { [weak self] in self?.show(notice: $0) }
    deck.onDictation = { [weak self] in self?.mic(down: $0) }
    view.addSubview(deck)
    notice.font = Chrome.uiFont(.secondary, .medium)
    notice.textAlignment = .center
    notice.numberOfLines = 2
    notice.layer.cornerRadius = 14
    notice.layer.cornerCurve = .continuous
    notice.clipsToBounds = true
    notice.alpha = 0
    view.addSubview(notice)
    style()
    registerForTraitChanges([AppThemeTrait.self]) { (self: Self, _) in self.style() }
    NotificationCenter.default.addObserver(self, selector: #selector(voiceChanged), name: .voiceStateChanged, object: nil)
    apply(progress: 0)
  }

  private func style() {
    ground.backgroundColor = Chrome.UI.bg
    notice.backgroundColor = Chrome.UI.raised
    notice.textColor = Chrome.UI.fg
  }

  /// iOS 26 tracks what this reads and runs it again on a change: the function row follows the Mac's lock.
  override func updateProperties() {
    super.updateProperties()
    _ = session.locked
    _ = MacUnlock.shared.isEnrolled
    _ = MacUnlock.shared.busy
    deck.update(listening: listening)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let bounds = view.bounds
    // The fold across the window; the middle until the hinge reports one.
    var fold = CGRect(x: bounds.minX, y: bounds.midY - 20, width: bounds.width, height: 40)
    if #available(iOS 27.1, *), let region = view.reservedRegions(kind: .division).first(where: \.isActive),
       region.frame.width > region.frame.height {
      fold = region.frame
    }
    ground.frame = bounds
    // Transforms run while fold mode comes and goes: frames go through bounds and centre.
    let top = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(fold.minY - bounds.minY, 0))
      .insetBy(dx: Self.inset, dy: Self.inset)
    pictureFrame.bounds = CGRect(origin: .zero, size: top.size)
    pictureFrame.center = CGPoint(x: top.midX, y: top.midY)
    picture.view.frame = pictureFrame.bounds
    let bottom = CGRect(x: bounds.minX, y: fold.maxY, width: bounds.width, height: max(bounds.maxY - fold.maxY, 0))
    deck.bounds = CGRect(origin: .zero, size: bottom.size)
    deck.center = CGPoint(x: bottom.midX, y: bottom.midY)
    layoutNotice()
    let layout = "bounds=\(Int(bounds.width))x\(Int(bounds.height)) fold=\(fold.minY)-\(fold.maxY)"
      + " safe=\(Int(view.safeAreaInsets.top)),\(Int(view.safeAreaInsets.bottom))"
    if layout != loggedLayout {
      loggedLayout = layout
      DiagnosticLog.record(.scene, "fold-layout", layout)
    }
  }

  // MARK: Coming and going

  /// Rise: Term steps back and fades, the picture grows into the upper half
  /// and the rows of keys rise one after another, nearest the fold first.
  private func apply(progress p: CGFloat) {
    progress = p
    let q = 1 - pow(1 - p, 3)
    let moves = !UIAccessibility.isReduceMotionEnabled
    ground.alpha = p
    // Fully risen, Term rests as it was under the ground; only the motion moves it.
    let resting = p >= 1
    term?.alpha = resting ? 1 : min(max(1 - p * 1.6, 0), 1)
    term?.transform = moves && !resting ? CGAffineTransform(scaleX: 1 - 0.04 * q, y: 1 - 0.04 * q) : .identity
    pictureFrame.alpha = min(p * 1.4, 1)
    let s = moves ? 0.93 + 0.07 * q : 1
    pictureFrame.transform = CGAffineTransform(scaleX: s, y: s)
    deck.alpha = min(p * 2, 1)
    deck.transform = moves ? CGAffineTransform(translationX: 0, y: (1 - q) * 70) : .identity
    deck.rise(moves ? p : 1)
  }

  /// Comes in (0.35 s) or goes (0.22 s, quicker), from wherever a
  /// transition the other way left it.
  func transition(entering: Bool, completion: @escaping () -> Void) {
    loadViewIfNeeded()
    view.isUserInteractionEnabled = entering
    let to: CGFloat = entering ? 1 : 0
    let full: CFTimeInterval = UIAccessibility.isReduceMotionEnabled ? 0.2 : entering ? 0.35 : 0.22
    motion = Motion(from: progress, to: to, start: CACurrentMediaTime(),
                    duration: max(full * abs(to - progress), 0.01), done: completion)
    if link == nil {
      let link = CADisplayLink(target: FrameTarget(self), selector: #selector(FrameTarget.fire))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      self.link = link
    }
  }

  fileprivate func frame() {
    guard let motion else { return }
    let t = min((CACurrentMediaTime() - motion.start) / motion.duration, 1)
    apply(progress: motion.from + (motion.to - motion.from) * t)
    guard t >= 1 else { return }
    self.motion = nil
    link?.invalidate()
    link = nil
    motion.done()
  }

  /// Fold mode went: everything held on the Mac lets go, and dictation started here stops.
  func releaseAll() {
    deck.releaseAll()
    if listening, Dictation.shared.isListening { Dictation.shared.stop() }
    listening = false
  }

  // MARK: Notices and dictation

  private func show(notice text: String) {
    notice.text = text
    layoutNotice()
    UIView.animate(withDuration: 0.2) { self.notice.alpha = 1 }
    noticeTimer?.invalidate()
    noticeTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        UIView.animate(withDuration: 0.2) { self.notice.alpha = 0 }
      }
    }
  }

  private func layoutNotice() {
    let width = min(pictureFrame.bounds.width - 32, 420)
    let size = notice.sizeThatFits(CGSize(width: width - 28, height: 60))
    let frame = CGSize(width: min(size.width + 28, width), height: max(size.height + 12, 28))
    notice.bounds = CGRect(origin: .zero, size: frame)
    notice.center = CGPoint(x: pictureFrame.center.x, y: pictureFrame.frame.maxY - 16 - frame.height / 2)
  }

  /// The mic key: a tap starts Term's dictation and the next one stops it; held, it listens until it lifts.
  private func mic(down: Bool) {
    let dictation = Dictation.shared
    if down {
      if dictation.isListening {
        dictation.stop()
        micDown = nil
      } else {
        dictation.start(in: self)
        micDown = CACurrentMediaTime()
      }
    } else if let downAt = micDown {
      micDown = nil
      if CACurrentMediaTime() - downAt > Self.holdToTalk, dictation.isListening { dictation.stop() }
    }
    voiceChanged()
  }

  @objc private func voiceChanged() {
    listening = Dictation.shared.isListening
    deck.update(listening: listening)
  }

  /// The display link's target, so it never keeps the controller alive.
  private final class FrameTarget: NSObject {
    weak var controller: FoldModeController?
    init(_ controller: FoldModeController) { self.controller = controller }
    @MainActor @objc func fire(_ link: CADisplayLink) {
      guard let controller else { link.invalidate(); return }
      controller.frame()
    }
  }
}

extension FoldModeController: DictationTarget {
  /// The Mac this picture drives, through this session's connection.
  var dictationDestination: DictationDestination? {
    guard let host = session.host else { return nil }
    return DictationDestination(host: host.id, tmuxSession: nil, connection: session, acceptsInput: session.drivable)
  }

  func typeDictation(_ text: String) { session.type(text) }

  func dictationNotice(_ text: String) { show(notice: text) }

  func dictationNeedsSettings() { show(notice: "Add an OpenRouter key in Settings › Voice to dictate") }
}
