import UIKit

/// Where a window's view controllers are, for capturing it and presenting over it.
@MainActor
enum ImproveWindow {
  static func topController(in window: UIWindow) -> UIViewController? {
    var top = window.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  /// Whether an Improve sheet is open, under whatever it presents (Settings › Voice) included.
  static func isImproving(in window: UIWindow) -> Bool {
    var controller = window.rootViewController
    while let c = controller {
      if c is ImproveSheetController { return true }
      controller = c.presentedViewController
    }
    return false
  }

  static func space(in window: UIWindow) -> SpaceController? {
    (window.rootViewController as? UINavigationController)?.viewControllers.first as? SpaceController
  }

  /// The window he is looking at.
  static var active: UIWindow? {
    UIApplication.shared.connectedScenes.lazy
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }?.keyWindow
  }
}

/// Opens Improve over a window: a two-finger touch and hold anywhere (installed once, on the
/// window, so it works over sheets and full-screen covers), or the Settings row.
@MainActor
final class ImproveTrigger: NSObject, UIGestureRecognizerDelegate {
  private weak var window: UIWindow?

  /// Nil when this build has no Mac to send to.
  init?(window: UIWindow) {
    guard ImproveConfig.hostAlias != nil else { return nil }
    self.window = window
    super.init()
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    hold.numberOfTouchesRequired = 2
    hold.minimumPressDuration = 0.5
    hold.cancelsTouchesInView = false
    hold.delegate = self
    window.addGestureRecognizer(hold)
  }

  @objc private func held(_ hold: UILongPressGestureRecognizer) {
    guard hold.state == .began, let window else { return }
    Self.present(in: window, source: "hold")
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }

  /// The Screen tab's two-finger hold is the Mac's: Improve is in Settings there.
  func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    !Self.isOnScreen(touch.view)
  }

  /// A two-finger tap (new tab) has no time limit, so a held touch would also open a tab when
  /// it lifts. The tap waits for the hold to fail, which at a lift is the same instant: a quick
  /// tap is not delayed, and a hold that opened Improve is not also a tap.
  func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
    guard let tap = other as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 2, tap.numberOfTapsRequired == 1
    else { return false }
    return !Self.isOnScreen(tap.view)
  }

  private static func isOnScreen(_ view: UIView?) -> Bool {
    var view = view
    while let v = view {
      if v is ScreenView { return true }
      view = v.superview
    }
    return false
  }

  /// Captures the window first, so the screenshot is the screen as it was, then opens the sheet.
  static func present(in window: UIWindow, source: String) {
    guard let alias = ImproveConfig.hostAlias, !ImproveWindow.isImproving(in: window),
          let top = ImproveWindow.topController(in: window) else { return }
    let screenshot = ImproveCapture.image(of: window)
    let screen = ImproveIdentity.screen(in: window)
    let terminal = ImproveWindow.space(in: window)?.focusedTab?.view
    let hadKeyboard = terminal?.isFirstResponder == true
    terminal?.resignFirstResponder()
    let model = ImproveModel(screenshot: screenshot, screen: screen, host: alias)
    let sheet = ImproveSheetController(model: model)
    sheet.onDismiss = { if hadKeyboard { terminal?.becomeFirstResponder() } }
    DiagnosticLog.record(.improve, "opened", "source=\(source) screen=\(DiagnosticLog.name(screen.name))")
    top.present(sheet, animated: true)
  }

  /// The Settings row.
  static func presentFromActiveWindow() {
    if let window = ImproveWindow.active { present(in: window, source: "settings") }
  }
}
