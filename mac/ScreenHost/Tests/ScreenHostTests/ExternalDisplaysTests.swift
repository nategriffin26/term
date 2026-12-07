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
    private let dell = ExternalDisplays.Identity(vendor: 0x10AC, model: 61800, serial: 842_487_618)
    private let home = (origin: CGPoint(x: 1728, y: -687), modeID: Int32(55))
    private var slots: [ExternalDisplays.Slot] = []
    private var places: [UInt32: (origin: CGPoint, modeID: Int32)] = [:]
    /// Displays the window server leaves dark when asked to light them.
    private var refuse: Set<UInt32> = []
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
              place: { [unowned self] id in self.places[id] ?? (.zero, 0) },
              enable: { [unowned self] ids, enabled in
                  DispatchQueue.main.async {
                      for index in self.slots.indices where ids.contains(self.slots[index].id) {
                          if enabled, self.refuse.contains(self.slots[index].id) { continue }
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

    private func lit(_ id: UInt32) -> Bool { slots.first { $0.id == id }?.active ?? false }

    /// The slots the record on disk leads the next host to.
    private var recorded: Set<UInt32> {
        guard let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(ExternalDisplays.Record.self, from: data) else { return [] }
        return Set(record.gone.compactMap { ExternalDisplays.slot(for: $0, in: slots)?.id })
    }

    /// No external display is dark without the record leading back to it.
    private func assertNoneLost(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for slot in slots where !slot.builtIn && !slot.active {
            XCTAssertTrue(recorded.contains(slot.id), "display \(slot.id) is dark and not recorded: \(message)", file: file, line: line)
        }
    }

    // Bug: Screen Host restarted while its own Built-in only was still taking
    // effect. The new host read the external display as lit, counted it as
    // back and deleted the record; the reconnect didn't take, so the display
    // went dark with nothing left to bring it back.
    func testADisplayThatStillReadsLitIsNotCountedBack() {
        var dying: ExternalDisplays? = ExternalDisplays(file: file, server: server)
        dying?.request(connected: false)  // its disable lands a moment later
        dying = nil
        refuse = [2]
        let started = ExternalDisplays(file: file, server: server)
        started.connect()  // what Host.start does
        spin(seconds: 8) { !started.state.changing }
        spin(seconds: 0.3) { false }  // whatever the window server still had queued lands
        XCTAssertFalse(sceptreLit, "the disable landed and the reconnect didn't take")
        assertNoneLost("after a refused reconnect")
    }

    // Bug: two identical monitors renumbered by a sleep while Built-in only
    // held them off. All displays matched both records to one monitor, lit
    // only that one and deleted the record of the other, which stayed dark.
    func testIdenticalMonitorsRenumberedInSleepBothComeBack() {
        slots = [slots[0], .init(id: 2, identity: dell, builtIn: false, active: true),
                 .init(id: 3, identity: dell, builtIn: false, active: true)]
        places[3] = (CGPoint(x: 1728, y: 753), 119)
        let displays = ExternalDisplays(file: file, server: server)
        displays.request(connected: false)
        spin { !displays.state.changing && !lit(2) && !lit(3) }
        // The Mac sleeps; the dark monitors wake as 3 and 5.
        slots[1].id = 3
        slots[2].id = 5
        places = [1: places[1]!, 3: places[2]!, 5: places[3]!]
        displays.request(connected: true)
        spin(seconds: 8) { !displays.state.changing }
        XCTAssertTrue(lit(3) && lit(5), "both monitors are back")
        assertNoneLost("after All displays")
        XCTAssertFalse(everDark)
    }

    // Bug: a sleep during All displays gave the display whose reconnect
    // didn't take the ID of the one that did. The host checked the old IDs,
    // and the record it kept led to the lit display, not the dark one.
    func testADisplayStillDarkAfterASleepStaysRecordedUnderItsNewID() {
        slots.append(.init(id: 3, identity: dell, builtIn: false, active: true))
        places[3] = (CGPoint(x: 1728, y: 753), 119)
        let displays = ExternalDisplays(file: file, server: server)
        displays.request(connected: false)
        spin { !displays.state.changing && !lit(2) && !lit(3) }
        refuse = [2]
        displays.request(connected: true)
        spin(seconds: 0.6) { false }
        // The Mac sleeps mid-wait: the dark Sceptre wakes as 3, the lit Dell as 2.
        slots[1].id = 3
        slots[2].id = 2
        refuse = []
        spin(seconds: 8) { !displays.state.changing }
        XCTAssertFalse(lit(3), "the Sceptre is still dark")
        assertNoneLost("after a sleep mid-switch")
    }

    // Bug: Built-in only held one monitor off; an identical one plugged in
    // took its old ID in a sleep. On waking the host took the new, lit
    // monitor for the one that went and switched it off.
    func testAWakeLeavesIdenticalMonitorsAsTheyAre() {
        slots[1].identity = dell
        let displays = ExternalDisplays(file: file, server: server)
        displays.request(connected: false)
        spin { !displays.state.changing && !lit(2) }
        // The Mac sleeps with a second, identical monitor plugged in: it wakes
        // as 2, and macOS lights the first again as 3.
        slots[1].id = 3
        slots[1].active = true
        slots.append(.init(id: 2, identity: dell, builtIn: false, active: true))
        displays.woke()
        spin(seconds: 0.3) { false }
        XCTAssertTrue(lit(2), "the monitor Built-in only never switched off stays lit")
        assertNoneLost("after the wake")
    }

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
