import XCTest
@testable import ScreenHost
import ScreenProtocol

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

/// Built-in only and All displays against a stand-in window server: a lit
/// built-in display and one external display whose switch takes effect a
/// moment after it is asked for, as the real one does.
final class ExternalDisplaySwitchTests: XCTestCase {
    private let sceptre = ExternalDisplays.Identity(vendor: 0x4E14, model: 34115, serial: 0)
    private let home = (origin: CGPoint(x: 1728, y: -687), modeID: Int32(55))
    private var slots: [ExternalDisplays.Slot] = []
    private var places: [UInt32: (origin: CGPoint, modeID: Int32)] = [:]
    private var everDark = false
    private var file: URL!

    override func setUp() {
        slots = [.init(id: 1, identity: .init(vendor: 0x610, model: 0xA05F, serial: 7), builtIn: true, active: true),
                 .init(id: 2, identity: sceptre, builtIn: false, active: true)]
        places = [1: (.zero, 54), 2: home]
        everDark = false
        file = FileManager.default.temporaryDirectory.appending(path: "external-displays-\(UUID().uuidString).json")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    private var server: ExternalDisplays.WindowServer {
        .init(slots: { [unowned self] in self.slots },
              isActive: { [unowned self] id in self.slots.first { $0.id == id }?.active ?? false },
              place: { [unowned self] id in self.places[id] ?? (.zero, 0) },
              enable: { [unowned self] ids, enabled in
                  DispatchQueue.main.async {
                      for index in self.slots.indices where ids.contains(self.slots[index].id) {
                          self.slots[index].active = enabled
                          // macOS lights a returning display beside the built-in one, not where it was.
                          if enabled { self.places[self.slots[index].id] = (CGPoint(x: 1728, y: 0), 55) }
                      }
                      if ExternalDisplays.dark(self.slots) { self.everDark = true }
                  }
              },
              restore: { [unowned self] moved in
                  for (saved, id) in moved { self.places[id] = (CGPoint(x: saved.x, y: saved.y), saved.modeID) }
              })
    }

    private var sceptreLit: Bool { slots[1].active }

    private func spin(seconds: Double = 5, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // Bug: Screen Host quit or crashed in the middle of Built-in only, and the
    // external display stayed dark until the Mac restarted.
    func testAHostThatDiesMidSwitchConnectsTheDisplayWhenItStartsAgain() {
        var dying: ExternalDisplays? = ExternalDisplays(file: file, server: server)
        dying?.request(connected: false)
        dying = nil
        spin { !sceptreLit }
        XCTAssertFalse(sceptreLit, "the switch the host asked for still happens")

        let started = ExternalDisplays(file: file, server: server)
        started.connect()  // what Host.start does
        spin { started.state == .init(connected: true, available: true, changing: false) }
        XCTAssertTrue(sceptreLit)
        XCTAssertEqual(places[2]?.origin, home.origin, "back where it was")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(everDark)
    }

    // Bug: All displays tapped while Built-in only was still under way got no
    // answer, so the phone's Displays key kept waiting and took no more taps.
    func testRapidSwitchesAreEachAnsweredAndEndWhereTheMacIs() {
        let displays = ExternalDisplays(file: file, server: server)
        var answers: [ScreenWire.ExternalDisplayState] = []
        displays.onChange = { answers.append($0) }
        for connected in [false, true, false, true, false, true, false] {
            let before = answers.count
            displays.request(connected: connected)
            XCTAssertGreaterThan(answers.count, before, "the request for connected=\(connected) is answered")
            // The next tap comes before the switch has finished.
            spin(seconds: 0.07) { false }
        }
        spin { answers.last?.changing == false }
        XCTAssertEqual(answers.last?.changing, false)
        XCTAssertEqual(answers.last?.connected, sceptreLit, "the state says what the Mac shows")
        XCTAssertEqual(displays.record == nil, sceptreLit)
        if sceptreLit { XCTAssertEqual(places[2]?.origin, home.origin) }
        XCTAssertFalse(everDark)
    }
}
