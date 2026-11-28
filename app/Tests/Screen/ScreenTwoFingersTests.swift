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

  // Bug (on the Duo): a quick pinch let go just past Fit sprang back to the
  // display instead of opening the overview of every display.
  func testAQuickPinchLetGoJustPastFitOpensTheOverview() {
    XCTAssertTrue(FoldPinchRelease.opensOverview(zoom: 0.96, velocity: -3))
    XCTAssertTrue(FoldPinchRelease.opensOverview(zoom: 0.85, velocity: 0), "a slow pinch past it too")
    XCTAssertFalse(FoldPinchRelease.opensOverview(zoom: 0.96, velocity: 0), "a slow one just past Fit springs back")
    XCTAssertFalse(FoldPinchRelease.opensOverview(zoom: 1.6, velocity: -3), "zooming back out of a zoom")
  }

  // Bug: no way back from the overview by pinching in on a display.
  func testPinchingInOnTheOverviewShowsTheDisplay() {
    XCTAssertTrue(FoldPinchRelease.leavesOverview(zoom: 1.04, velocity: 2.5))
    XCTAssertTrue(FoldPinchRelease.leavesOverview(zoom: 1.3, velocity: 0))
    XCTAssertFalse(FoldPinchRelease.leavesOverview(zoom: 1.04, velocity: 0), "a small slow pinch keeps the overview")
  }
}
