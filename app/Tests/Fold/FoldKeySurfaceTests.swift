import CoreGraphics
import XCTest
@testable import Term

/// Fold mode's keys as a trackpad: touch sequences as fingers play them,
/// and what reaches the Mac.
final class FoldKeySurfaceTests: XCTestCase {
  private var surface = FoldKeySurface()
  private var actions: [FoldKeySurface.Action] = []

  private static func key(_ id: String) -> FoldKeySurface.Key { FoldKeySurface.Key(id: id) }
  private static let space = FoldKeySurface.Key(id: "space", pointsWhenHeld: true)
  private static let delete = FoldKeySurface.Key(id: "delete", repeats: true)

  private func down(_ id: Int, _ key: FoldKeySurface.Key?, _ x: CGFloat, _ y: CGFloat = 100, at t: TimeInterval) {
    actions += surface.began(id, key: key, at: CGPoint(x: x, y: y), time: t)
  }
  private func move(_ id: Int, _ x: CGFloat, _ y: CGFloat = 100, at t: TimeInterval) {
    actions += surface.moved(id, to: CGPoint(x: x, y: y), time: t)
  }
  private func up(_ id: Int, _ x: CGFloat, _ y: CGFloat = 100, at t: TimeInterval) {
    actions += surface.ended(id, at: CGPoint(x: x, y: y), time: t)
  }
  private func tick(_ t: TimeInterval) { actions += surface.tick(time: t) }

  /// Only what the Mac receives: keys, clicks, the button, scrolls.
  private var sent: [FoldKeySurface.Action] {
    actions.filter {
      switch $0 {
      case .pressed, .pointing, .point: false
      default: true
      }
    }
  }

  /// A finger sliding from (100, 100) across `dx` and lifting.
  private func slide(_ id: Int, on key: FoldKeySurface.Key, by dx: CGFloat, from t: TimeInterval) {
    down(id, key, 100, at: t)
    move(id, 100 + dx / 2, at: t + 0.05)
    move(id, 100 + dx, at: t + 0.1)
    up(id, 100 + dx, at: t + 0.15)
  }

  // Bug (seen in the lab): after moving the pointer, the first tap clicked
  // and the second typed a key, so double-click never worked; a slide also
  // typed the key it started on.
  func testAfterPointingTwoQuickTapsDoubleClickAndLaterTapsTypeAgain() {
    slide(0, on: Self.key("a"), by: 60, from: 0)
    down(1, Self.key("s"), 160, at: 0.4)
    up(1, 160, at: 0.45)
    down(2, Self.key("s"), 162, 101, at: 0.6)
    up(2, 162, 101, at: 0.65)
    down(3, Self.key("d"), 200, at: 2)
    up(3, 200, at: 2.05)
    XCTAssertEqual(sent, [.click(count: 1), .click(count: 2), .type("d")])
  }

  // Bug: two fingers tapped right after pointing typed two keys instead of
  // right-clicking; or two keys typed together while typing right-clicked.
  func testTwoFingersRightClickAfterPointingButTypeTheirKeysWhileTyping() {
    slide(0, on: Self.key("a"), by: 60, from: 0)
    down(1, Self.key("s"), 160, at: 0.3)
    down(2, Self.key("d"), 190, at: 0.34)
    up(1, 160, at: 0.42)
    up(2, 190, at: 0.44)
    XCTAssertEqual(sent, [.rightClick])

    actions = []
    down(3, Self.key("t"), 300, at: 3)
    down(4, Self.key("h"), 400, at: 3.04)
    up(3, 300, at: 3.1)
    up(4, 400, at: 3.12)
    down(5, Self.key("e"), 250, at: 3.3)
    down(6, Self.key("n"), 420, at: 3.42)
    up(5, 250, at: 3.45)
    up(6, 420, at: 3.5)
    XCTAssertEqual(sent, [.type("t"), .type("h"), .type("e"), .type("n")])
  }

  // Bug: lifting to keep moving the pointer (a second slide just after the
  // first) held the button down and dragged; holding still before moving
  // did not drag.
  func testOnlyAFingerHeldStillAfterPointingDrags() {
    slide(0, on: Self.key("a"), by: 60, from: 0)
    slide(1, on: Self.key("s"), by: 40, from: 0.35)
    XCTAssertEqual(sent, [], "a second slide only moves the pointer")

    down(2, Self.key("d"), 200, at: 0.8)
    tick(1.15)
    move(2, 240, at: 1.2)
    move(2, 260, at: 1.3)
    up(2, 260, at: 1.4)
    XCTAssertEqual(sent, [.drag(true), .drag(false)])
  }

  // Bug: two fingers moving together on the keys moved the pointer or
  // typed instead of scrolling.
  func testTwoFingersMovingTogetherScroll() {
    down(0, Self.key("j"), 300, at: 0)
    down(1, Self.key("k"), 340, at: 0.03)
    move(0, 300, 130, at: 0.1)
    move(1, 340, 130, at: 0.1)
    move(0, 300, 160, at: 0.15)
    move(1, 340, 160, at: 0.15)
    up(0, 300, 160, at: 0.2)
    up(1, 340, 160, at: 0.2)
    XCTAssertTrue(sent.contains { if case .scroll = $0 { true } else { false } })
    XCTAssertTrue(sent.allSatisfy {
      switch $0 {
      case .scroll, .scrollEnded: true
      default: false
      }
    }, "\(sent)")
  }

  // Bug: holding the space bar to point typed a space when it lifted, or
  // never turned the keys into a trackpad (small moves did nothing).
  func testHoldingTheSpaceBarPointsAndTypesNoSpace() {
    down(0, Self.space, 300, at: 0)
    tick(0.35)
    XCTAssertTrue(actions.contains(.pointing(true)), "the keys show they are a trackpad")
    move(0, 305, at: 0.5)
    up(0, 305, at: 0.6)
    XCTAssertTrue(actions.contains(.point(CGVector(dx: 5, dy: 0))), "\(actions)")
    XCTAssertEqual(sent, [])

    down(1, Self.space, 300, at: 2)
    up(1, 300, at: 2.08)
    XCTAssertEqual(sent, [.type("space")], "a tap still types a space")
  }

  // Bug: holding delete deleted one character, or one more when it lifted.
  // The Mac sees what its own keyboard sends: repeated key downs, one up.
  func testHeldDeleteRepeatsUntilItLifts() {
    down(0, Self.delete, 600, at: 0)
    tick(0.2)
    tick(0.41)
    tick(0.49)
    up(0, 600, at: 0.52)
    XCTAssertEqual(sent, [.keyDown("delete"), .keyDown("delete"), .keyUp("delete")])
  }

  // Bug: the system taking one of two fingers that landed together still
  // typed both keys when the other lifted.
  func testACancelledFingerOfTwoTypesNothing() {
    down(0, Self.key("a"), 100, at: 0)
    down(1, Self.key("s"), 140, at: 0.04)
    actions += surface.cancelled(0)
    up(1, 140, at: 0.1)
    XCTAssertEqual(sent, [])
  }
}
