import XCTest
@testable import Term

/// When fold mode comes up and goes, as the hinge moves through the angles
/// the Duo simulator reports (iOS 27.1: 180 flat; the fold region turns on
/// once the hinge rests partly open and goes when it opens flat).
final class FoldPostureTests: XCTestCase {
  private var posture = FoldPosture()

  /// The hinge at `angle`, the fold across the window while it is under 175° (the simulator's flat edge).
  private func hinge(_ angle: Double, inner: Bool = true) -> Bool {
    posture.update(tabletop: angle < 175, hingeDegrees: angle, innerDisplay: inner)
    return posture.isUp
  }

  // Bug: the inner display held upright and only slightly bent (the fold
  // region already active at 170°) turning into the laptop.
  func testComesUpOnlyOnceFoldedTo150Degrees() {
    XCTAssertEqual([175, 170, 160, 151, 150].map { hinge($0) }, [false, false, false, false, true])
  }

  // Bug: fold mode dismissed when the Duo opens all the way flat (it stays until closed).
  func testStaysUpWhenTheDuoOpensFlatOrFoldsAgain() {
    XCTAssertTrue(hinge(110))
    XCTAssertEqual([140, 170, 180, 180, 120].map { hinge($0) }, [true, true, true, true, true])
  }

  // Bug: the close button undone at once by the Duo still standing folded,
  // or by a hinge wobbling around 150°; it comes back only after opening.
  func testAfterTheCloseButtonComesBackOnlyOnceOpenedAndFoldedAgain() {
    XCTAssertTrue(hinge(110))
    posture.close()
    XCTAssertEqual([110, 160, 150, 120].map { hinge($0) }, [false, false, false, false], "opened only to 160°")
    XCTAssertEqual([170, 110].map { hinge($0) }, [false, true])
  }

  // Bug: after the close button, turning the folded Duo sideways and back
  // (the fold no longer across the window for a moment) brought it back.
  func testAfterTheCloseButtonTurningTheDuoDoesNotBringItBack() {
    XCTAssertTrue(hinge(110))
    posture.close()
    posture.update(tabletop: false, hingeDegrees: 110, innerDisplay: true)
    XCTAssertFalse(hinge(110))
  }

  // Bug: the laptop's halves drawn on the outer display after the Duo shuts.
  func testGoesWhenTheWindowLeavesTheInnerDisplay() {
    XCTAssertTrue(hinge(110))
    posture.update(tabletop: false, hingeDegrees: 0, innerDisplay: false)
    XCTAssertFalse(posture.isUp)
    XCTAssertTrue(hinge(110), "opened again and folded, it comes back")
  }

  // Bug: no fold mode before the first hinge report, though the fold region
  // (active only partly open) already shows the Duo standing folded.
  func testTheFoldRegionAloneDecidesBeforeAnyHingeReport() {
    posture.update(tabletop: true, hingeDegrees: nil, innerDisplay: true)
    XCTAssertTrue(posture.isUp)
  }
}
