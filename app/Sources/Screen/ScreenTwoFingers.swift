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

/// One pinch in fold mode, read from the fingers rather than the picture.
/// The picture stops shrinking at `ScreenViewport.rubberZoom`; the fingers'
/// scale (their distance over the distance where the pinch began) keeps
/// going, so a quick pinch past the clamp is still known to be one.
///
/// As they lift, the fingers' contact points can spring apart within a few
/// hundredths of a second: on the Duo, a quick pinch out ended zoomed in.
/// So where the pinch ended is read from before the final `lift` seconds,
/// while its speed and reach count from every move: springing apart can
/// neither undo a pinch out nor make one.
struct FoldPinch {
  /// Let go at this scale or below: every display.
  static let overviewScale: CGFloat = 0.9
  /// On the overview, let go at this scale or above: the display under the fingers.
  static let displayScale: CGFloat = 1.1
  /// A pinch this quick (natural-log scale per second, over at least `span`)
  /// goes all the way however short it is, once it moved `quickReach`.
  static let quickRate: CGFloat = 1
  static let quickReach: CGFloat = 0.03
  static let span: CFTimeInterval = 0.02
  /// The fingers lifting: where the pinch ended is read from before this.
  static let lift: CFTimeInterval = 0.04
  /// From further in than this zoom, a pinch out zooms without opening the overview.
  static let nearFit: CGFloat = 1.15

  /// The picture's zoom when the pinch began.
  let startZoom: CGFloat
  /// The fingers' scale over time, from 1 where the pinch began.
  private(set) var samples: [(time: CFTimeInterval, scale: CGFloat)]

  init(zoom: CGFloat, at time: CFTimeInterval) {
    startZoom = zoom
    samples = [(time, 1)]
  }

  /// The fingers' distance changed by `factor` since the last move.
  mutating func moved(by factor: CGFloat, at time: CFTimeInterval) {
    samples.append((time, (samples.last?.scale ?? 1) * factor))
  }

  /// The pinch when the fingers let go.
  struct Reading: Equatable {
    /// Where it ended, before the fingers lifted, and how far it went that way.
    var scale: CGFloat = 1
    var settledLowest: CGFloat = 1
    var settledHighest: CGFloat = 1
    /// How far it went, every move counted.
    var lowest: CGFloat = 1
    var highest: CGFloat = 1
    /// The quickest closing and opening, natural-log scale per second.
    var fastestOut: CGFloat = 0
    var fastestIn: CGFloat = 0
  }

  func reading(at release: CFTimeInterval) -> Reading {
    var reading = Reading()
    var from = 0
    for (index, now) in samples.enumerated() {
      if index == 0 || now.time <= release - Self.lift {
        reading.scale = now.scale
        reading.settledLowest = min(reading.settledLowest, now.scale)
        reading.settledHighest = max(reading.settledHighest, now.scale)
      }
      reading.lowest = min(reading.lowest, now.scale)
      reading.highest = max(reading.highest, now.scale)
      // The rate since the latest move at least `span` earlier.
      while from + 1 < index, now.time - samples[from + 1].time >= Self.span { from += 1 }
      let then = samples[from]
      let dt = now.time - then.time
      guard dt >= Self.span, then.scale > 0, now.scale > 0 else { continue }
      let rate = log(then.scale / now.scale) / CGFloat(dt)
      reading.fastestOut = max(reading.fastestOut, rate)
      reading.fastestIn = max(reading.fastestIn, -rate)
    }
    return reading
  }

  /// From Fit or near it: a quick pinch out, however short, or any pinch let go past `overviewScale`.
  func opensOverview(_ reading: Reading) -> Bool {
    guard startZoom <= Self.nearFit else { return false }
    // Fingers that spread first were zooming in, whatever their lift did.
    let quick = reading.fastestOut >= Self.quickRate && reading.lowest <= 1 - Self.quickReach
      && reading.settledHighest < 1 + Self.quickReach
    return quick || reading.scale <= Self.overviewScale
  }

  /// On the overview: a quick pinch in, however short, or any pinch let go past `displayScale`.
  func leavesOverview(_ reading: Reading) -> Bool {
    let quick = reading.fastestIn >= Self.quickRate && reading.highest >= 1 + Self.quickReach
      && reading.settledLowest > 1 - Self.quickReach
    return quick || reading.scale >= Self.displayScale
  }
}
