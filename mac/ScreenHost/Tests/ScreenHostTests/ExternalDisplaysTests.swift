import XCTest
@testable import ScreenHost

/// Built-in only: which displays may go, when they must come back, and
/// where a display that went is found again.
final class ExternalDisplaysTests: XCTestCase {
    private typealias Slot = ExternalDisplays.Slot
    private let apple = ExternalDisplays.Identity(vendor: 0x610, model: 0xA05F, serial: 7)
    private let sceptre = ExternalDisplays.Identity(vendor: 0x4E14, model: 34115, serial: 0)
    private let empty = ExternalDisplays.Identity(vendor: 0, model: 0, serial: 0)
    private let standIn = ExternalDisplays.Identity(vendor: 0x756E_6B6E, model: 0x7669_7274, serial: 0)

    // Bug: with the lid shut (the built-in display dark), Built-in only
    // disconnected the external display too and left no display lit.
    func testNothingGoesWhileTheBuiltInDisplayIsDark() {
        let lidShut = [Slot(id: 1, identity: apple, builtIn: true, active: false),
                       Slot(id: 2, identity: sceptre, builtIn: false, active: true)]
        XCTAssertEqual(ExternalDisplays.disconnectable(lidShut), [])
        let open = [Slot(id: 1, identity: apple, builtIn: true, active: true),
                    Slot(id: 2, identity: sceptre, builtIn: false, active: true),
                    Slot(id: 3, identity: empty, builtIn: false, active: false)]
        XCTAssertEqual(ExternalDisplays.disconnectable(open).map(\.id), [2])
    }

    // Bug: the stand-in display macOS lights when no real one is counted as
    // lit, so the external displays stayed off with the built-in one dark.
    func testTheStandInDisplayIsDark() {
        let stranded = [Slot(id: 1, identity: apple, builtIn: true, active: false),
                        Slot(id: 2, identity: sceptre, builtIn: false, active: false),
                        Slot(id: 6, identity: standIn, builtIn: false, active: true)]
        XCTAssertTrue(ExternalDisplays.dark(stranded))
        XCTAssertFalse(ExternalDisplays.dark([Slot(id: 1, identity: apple, builtIn: true, active: true)]))
    }

    // Bug: the external display came back from sleep under another ID, and
    // All displays found nothing to connect.
    func testADisplayIsFoundAgainUnderANewID() {
        let saved = ExternalDisplays.Saved(id: 2, identity: sceptre, x: 1728, y: -687, modeID: 55)
        let after = [Slot(id: 1, identity: apple, builtIn: true, active: true),
                     Slot(id: 2, identity: empty, builtIn: false, active: false),
                     Slot(id: 4, identity: sceptre, builtIn: false, active: false)]
        XCTAssertEqual(ExternalDisplays.slot(for: saved, in: after)?.id, 4)
        XCTAssertNil(ExternalDisplays.slot(for: saved, in: Array(after.prefix(2))), "unplugged")
    }
}
