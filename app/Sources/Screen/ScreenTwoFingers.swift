import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Two fingers on the picture: a scroll or a pinch, judged from where they
/// landed. A pinch changes the fingers' distance; a scroll carries both the
/// same way. A quick pinch with one finger racing in moves the pair's
/// midpoint too, so the midpoint's travel alone can't tell them apart.
enum TwoFingerGesture: Equatable {
  case undecided, scroll, pinch

  /// How far the fingers' distance or their midpoint moves before they decide.
  static let start: CGFloat = 10

  /// `landed` and `now` are the two fingers in either order.
  static func decide(landed: (CGPoint, CGPoint), now: (CGPoint, CGPoint)) -> TwoFingerGesture {
    func distance(_ f: (CGPoint, CGPoint)) -> CGFloat { hypot(f.1.x - f.0.x, f.1.y - f.0.y) }
    func middle(_ f: (CGPoint, CGPoint)) -> CGPoint { CGPoint(x: (f.0.x + f.1.x) / 2, y: (f.0.y + f.1.y) / 2) }
    let spread = abs(distance(now) - distance(landed))
    let a = middle(landed), b = middle(now)
    let travel = hypot(b.x - a.x, b.y - a.y)
    guard max(spread, travel) > start else { return .undecided }
    // One finger still and one moving changes the distance twice as much as the midpoint.
    return spread * 2 >= travel ? .pinch : .scroll
  }
}

/// Where each finger on a view landed, for as long as it stays down. A
/// recognizer that never recognizes, so it sees every touch begin and end
/// whatever the view's other recognizers do with them.
final class FingerLandings: UIGestureRecognizer {
  private(set) var points: [ObjectIdentifier: CGPoint] = [:]

  init() {
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesEnded = false
  }

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches { points[ObjectIdentifier(touch)] = touch.location(in: view) }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

  private func lift(_ touches: Set<UITouch>) {
    for touch in touches { points[ObjectIdentifier(touch)] = nil }
    // The last finger up: ready for the next touch.
    if points.isEmpty { state = .failed }
  }

  override func reset() { points.removeAll() }
}

/// Fold mode's pinch let go: from one display to the overview of every
/// display, or back. The fingers' speed counts, so a quick pinch that lifts
/// just past Fit goes as far as a slow one pinched further.
enum FoldPinchRelease {
  /// A pinch let go at this zoom of Fit, or flicked there, opens the overview.
  static let overviewZoom: CGFloat = 0.9
  /// On the overview, a pinch let go at this zoom, or flicked there, shows the display under it.
  static let displayZoom: CGFloat = 1.1
  /// How far ahead the pinch's speed carries it when the fingers lift, in seconds.
  static let carry: CGFloat = 0.15

  /// `velocity` is UIPinchGestureRecognizer's: scale per second.
  static func projected(zoom: CGFloat, velocity: CGFloat) -> CGFloat {
    zoom * max(1 + velocity * carry, 0.1)
  }

  static func opensOverview(zoom: CGFloat, velocity: CGFloat) -> Bool {
    zoom < 1 && projected(zoom: zoom, velocity: velocity) < overviewZoom
  }

  static func leavesOverview(zoom: CGFloat, velocity: CGFloat) -> Bool {
    projected(zoom: zoom, velocity: velocity) > displayZoom
  }
}
