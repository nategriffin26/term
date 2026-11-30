import CoreGraphics
import XCTest
@testable import Term

/// Two fingers on the Mac's picture, as they move: scroll or pinch, and
/// where a pinch let go in fold mode leads.
final class ScreenTwoFingersTests: XCTestCase {
  private let landed = (CGPoint(x: 200, y: 300), CGPoint(x: 400, y: 300))

  // Bug (on the Duo): a quick pinch from Fit, one finger racing in while the
  // other barely moved, carried the fingers' midpoint past the scroll
  // threshold before the pinch threshold was looked at, so it scrolled the
  // Mac and fold mode's overview never opened.
  func testAQuickPinchWithOneFingerRacingInIsAPinch() {
    let now = (CGPoint(x: 202, y: 301), CGPoint(x: 300, y: 296))
    XCTAssertEqual(TwoFingerGesture.decide(landed: landed, now: now), .pinch)
    XCTAssertEqual(TwoFingerGesture.decide(landed: landed, now: (now.1, now.0)), .pinch, "whichever finger is first")
  }

  // Bug: two fingers moving together, their distance drifting a little,
  // taken for a pinch instead of a scroll.
  func testTwoFingersMovingTogetherScroll() {
    let now = (CGPoint(x: 205, y: 340), CGPoint(x: 398, y: 342))
    XCTAssertEqual(TwoFingerGesture.decide(landed: landed, now: now), .scroll)
    XCTAssertEqual(TwoFingerGesture.decide(landed: landed, now: (CGPoint(x: 203, y: 304), CGPoint(x: 401, y: 303))),
                   .undecided, "barely moved")
  }

  /// A pinch replayed: the fingers' scale every 8 ms (about the Duo's touch
  /// rate) from where it began, let go one interval after the last move.
  private func replay(from zoom: CGFloat = 1, every ms: Double = 8, _ scales: [CGFloat]) -> (FoldPinch, FoldPinch.Reading) {
    var pinch = FoldPinch(zoom: zoom, at: 0)
    var last: CGFloat = 1
    for (index, scale) in scales.enumerated() {
      pinch.moved(by: scale / last, at: Double(index + 1) * ms / 1000)
      last = scale
    }
    return (pinch, pinch.reading(at: Double(scales.count + 1) * ms / 1000))
  }

  private func opens(from zoom: CGFloat = 1, every ms: Double = 8, _ scales: [CGFloat]) -> Bool {
    let (pinch, reading) = replay(from: zoom, every: ms, scales)
    return pinch.opensOverview(reading)
  }

  private func leaves(every ms: Double = 8, _ scales: [CGFloat]) -> Bool {
    let (pinch, reading) = replay(every: ms, scales)
    return pinch.leavesOverview(reading)
  }

  // Bug (a screen recording on the Duo, Nov 30): a quick pinch out from Fit stopped at
  // the picture's smallest zoom, then the fingers sprang apart as they
  // lifted and it ended zoomed in on the display instead of every display.
  func testAQuickPinchOutWhoseFingersSpringApartAsTheyLiftOpensTheOverview() {
    XCTAssertTrue(opens([0.97, 0.92, 0.86, 0.81, 0.78, 1.0, 1.2]))
  }

  // Bug (on the Duo): a quick pinch out too short to reach the overview's
  // scale sprang back to the display.
  func testAShortQuickPinchOutOpensTheOverview() {
    XCTAssertTrue(opens([0.99, 0.97, 0.95, 0.93]))
    XCTAssertTrue(opens(every: 12, [0.85, 0.7]), "two moves")
    XCTAssertFalse(opens(from: 2, [0.9, 0.8, 0.7, 0.6]), "from well in, a quick pinch out only zooms out")
  }

  // Bug: a slow small pinch out from Fit, meant to look, jumped to every display.
  func testASlowSmallPinchOutDoesNotOpenTheOverview() {
    XCTAssertFalse(opens(every: 60, [0.99, 0.98, 0.975, 0.97, 0.965, 0.96, 0.955, 0.95]))
    XCTAssertTrue(opens(every: 60, [0.97, 0.94, 0.91, 0.88, 0.86]), "slow and past the overview's scale")
  }

  // Bug: zooming in from Fit opened every display because the fingers'
  // contacts drew together as they lifted.
  func testZoomingInWhoseFingersDrawTogetherAsTheyLiftStaysOnTheDisplay() {
    XCTAssertFalse(opens([1.05, 1.12, 1.2, 1.3, 1.4, 1.4, 1.1, 0.9]))
  }

  // Bug: a quick pinch in on the overview too short to reach the display's
  // scale kept the overview; a pinch out on it whose fingers sprang apart
  // as they lifted left it.
  func testPinchingInOnTheOverviewShowsTheDisplay() {
    XCTAssertTrue(leaves([1.01, 1.03, 1.05, 1.06]))
    XCTAssertTrue(leaves(every: 60, [1.04, 1.08, 1.12, 1.15]), "slow and past the display's scale")
    XCTAssertFalse(leaves(every: 60, [1.01, 1.02, 1.03, 1.04, 1.05]), "a small slow pinch keeps the overview")
    XCTAssertFalse(leaves([0.95, 0.85, 0.75, 0.68, 0.65, 0.9, 1.15]), "a pinch out whose fingers sprang apart")
  }
}
