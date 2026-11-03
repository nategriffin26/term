import XCTest
@testable import Term

/// The menu dock in the status band, fed the geometry the Duo simulator
/// reports (iOS 27.1) for the outer display with the vertical bar off:
/// 466x678 pt, top inset 82, the camera at x 399.67 listed before the clock
/// and Wi-Fi's region, which starts at x 266.
@MainActor
final class StatusBandDockTests: XCTestCase {
  let outer = CGRect(x: 0, y: 0, width: 466, height: 678)
  let outerSafe = UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0)
  let camera = CGRect(x: 399.67, y: 29.33, width: 37, height: 37)
  let statusItems = CGRect(x: 266, y: 0, width: 200, height: 82)

  // Bug: the dock sized for the first region listed (the camera) runs under the clock.
  func testDockStopsAtTheClockWhicheverRegionComesFirst() throws {
    let frame = try XCTUnwrap(SpaceController.bandDockFrame(
      bounds: outer, safe: outerSafe, occlusions: [camera, statusItems], items: 6))
    XCTAssertLessThanOrEqual(frame.maxX, statusItems.minX)
    XCTAssertEqual(frame, CGRect(x: 14, y: 26, width: 252, height: 44))
  }

  // Bug: icons narrowed when they fit at full size.
  func testIconsKeepTheirFullTargetWhenTheyFit() {
    XCTAssertEqual(SpaceController.bandDockFrame(bounds: outer, safe: outerSafe, occlusions: [camera, statusItems], items: 5),
                   CGRect(x: 14, y: 26, width: 220, height: 44))
  }

  // Bug: targets squeezed under 40 pt instead of leaving the icons to the gestures.
  func testNoDockWhenIconsWouldGoUnderFortyPoints() {
    XCTAssertNil(SpaceController.bandDockFrame(bounds: outer, safe: outerSafe, occlusions: [statusItems], items: 7))
  }

  // Bug: a dock in a band shorter than its icons (a status bar that went away).
  func testNoDockInABandShorterThanTheIcons() {
    XCTAssertNil(SpaceController.bandDockFrame(
      bounds: outer, safe: UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0), occlusions: [], items: 5))
  }

  // Bug: the closed Duo without the dock and edge band, or a standard iPhone or inner landscape gaining them.
  func testDockSitsInTheBandOnlyOnTheDuosUprightInnerAndOuterDisplays() {
    let innerPortrait = CGRect(x: 0, y: 0, width: 669, height: 951)
    let innerLandscape = CGRect(x: 0, y: 0, width: 951, height: 669)
    let outerLandscape = CGRect(x: 0, y: 0, width: 678, height: 466)
    let phone = CGRect(x: 0, y: 0, width: 402, height: 874)
    XCTAssertTrue(SpaceController.dockInBand(regularWidth: false, bounds: outer, toolbar: false, duo: true))
    XCTAssertTrue(SpaceController.dockInBand(regularWidth: true, bounds: innerPortrait, toolbar: false, duo: false))
    XCTAssertFalse(SpaceController.dockInBand(regularWidth: true, bounds: innerLandscape, toolbar: true, duo: true))
    XCTAssertFalse(SpaceController.dockInBand(regularWidth: false, bounds: phone, toolbar: false, duo: false))
    XCTAssertFalse(SpaceController.dockInBand(regularWidth: false, bounds: outer, toolbar: true, duo: true))
    // Mid-fold UIKit lays out once with the new size class, the old bounds and no toolbar yet (seen in the posture log).
    XCTAssertFalse(SpaceController.dockInBand(regularWidth: false, bounds: innerLandscape, toolbar: false, duo: true))
    XCTAssertFalse(SpaceController.dockInBand(regularWidth: false, bounds: outerLandscape, toolbar: false, duo: true))
  }
}
