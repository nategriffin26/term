import AppKit
import CoreGraphics
import ScreenProtocol

/// Built-in only or All displays: the Mac's external displays disconnected in
/// software, as if their cables were pulled, then connected again where they
/// were. SkyLight's private display-enable call does it, as in displayplacer
/// and aspace: the display goes dark and leaves the display list, its windows
/// move to the built-in display, and they move back when it returns.
///
/// The change outlives this process for the login session, so what goes is
/// written down first, and the host connects it again when it starts. The
/// built-in display is never left the only display while it is dark.
final class ExternalDisplays {
    /// Which display a slot holds: a display ID can change hands after sleep or a replug.
    struct Identity: Codable, Equatable {
        var vendor: UInt32
        var model: UInt32
        var serial: UInt32
    }

    /// A display as the window server lists it, disconnected ones included.
    struct Slot: Equatable {
        var id: UInt32
        var identity: Identity
        var builtIn: Bool
        var active: Bool
        /// The stand-in macOS lights while no real display is: it shows nothing.
        var placeholder: Bool { identity.vendor == 0x756E_6B6E && identity.model == 0x7669_7274 }
    }

    /// An external display as it was before it went: where it sat and its resolution.
    struct Saved: Codable, Equatable {
        var id: UInt32
        var identity: Identity
        var x: Double
        var y: Double
        var modeID: Int32
    }

    /// The external displays that may go: none unless the built-in display is lit to take their windows.
    static func disconnectable(_ slots: [Slot]) -> [Slot] {
        guard slots.contains(where: { $0.builtIn && $0.active }) else { return [] }
        return slots.filter { !$0.builtIn && $0.active && !$0.placeholder }
    }

    /// No display a person can see is lit.
    static func dark(_ slots: [Slot]) -> Bool {
        !slots.contains { $0.active && !$0.placeholder }
    }

    /// The slot a saved display is in now: its old ID while that still holds
    /// it, otherwise the same display under a new ID. Nil once it is unplugged.
    static func slot(for saved: Saved, in slots: [Slot]) -> Slot? {
        if let same = slots.first(where: { $0.id == saved.id && $0.identity == saved.identity }) { return same }
        guard saved.identity.vendor != 0 else { return nil }
        return slots.first { !$0.builtIn && $0.identity == saved.identity }
    }

    /// What Built-in only took away, written down before it goes: the
    /// displays that went, and the built-in display's place, which moves when
    /// an external display that held the menu bar goes.
    struct Record: Codable, Equatable {
        var gone: [Saved]
        var builtIn: Saved
    }

    /// The state changed: connected, available or under way.
    var onChange: ((ScreenWire.ExternalDisplayState) -> Void)?
    /// Something went wrong that the person should read.
    var onFailure: ((String) -> Void)?

    private(set) var record: Record?
    private var changing = false
    private var published: ScreenWire.ExternalDisplayState?
    private let file: URL

    init(file: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".term/external-displays.json")) {
        self.file = file
        if let data = try? Data(contentsOf: file) { record = try? JSONDecoder().decode(Record.self, from: data) }
    }

    var state: ScreenWire.ExternalDisplayState {
        let slots = Self.slots() ?? []
        let lit = slots.contains { $0.builtIn && $0.active }
        let available = Self.calls != nil && (record != nil || (lit && !Self.disconnectable(slots).isEmpty))
        return .init(connected: record == nil, available: available, changing: changing)
    }

    /// Built-in only: every external display goes, once its place and resolution are written down.
    func disconnect() {
        guard !changing, record == nil else { return }
        guard let calls = Self.calls else { return fail(Self.unsupported) }
        guard let slots = Self.slots() else { return fail(Self.unreadable) }
        let targets = Self.disconnectable(slots)
        guard !targets.isEmpty, let builtIn = slots.first(where: { $0.builtIn && $0.active }) else {
            return fail("There is no external display to disconnect, or the built-in display is off.")
        }
        let next = Record(gone: targets.map(Self.saved), builtIn: Self.saved(builtIn))
        // Unwritten, they stay: a host that dies while they are gone connects them again on its next start.
        guard write(next) else { return fail("Term Screen Host couldn't write down where the displays sit, so they stay connected.") }
        record = next
        changing = true
        publish()
        Self.configure(targets.map(\.id), enabled: false, calls)
        settle(until: { targets.allSatisfy { CGDisplayIsActive($0.id) != 1 } }) { [weak self] in
            guard let self else { return }
            self.changing = false
            let stayed = targets.contains { CGDisplayIsActive($0.id) == 1 }
            if stayed || Self.slots().map(Self.dark) == true {
                // Refused, or nothing is left lit (the lid shut meanwhile): all of them come back.
                self.connect()
                if stayed { self.fail("The Mac didn't disconnect its external display.") }
                return
            }
            self.publish()
        }
    }

    /// All displays: the ones that went come back where they were, at their old resolution.
    func connect() {
        guard !changing, let record else { return }
        guard let calls = Self.calls else { return fail(Self.unsupported) }
        // Unread, the record stays for another try: an unreadable list is no proof a display is unplugged.
        guard let slots = Self.slots() else { return fail(Self.unreadable) }
        // An external display unplugged meanwhile has nothing to come back to.
        let back = record.gone.compactMap { saved in Self.slot(for: saved, in: slots).map { (saved, $0.id) } }
        let builtIn = Self.slot(for: record.builtIn, in: slots).map { (record.builtIn, $0.id) }
        changing = true
        publish()
        Self.configure(back.map(\.1), enabled: true, calls)
        // The window server's answer can be an error while the display does come back: its state decides.
        settle(until: { back.allSatisfy { CGDisplayIsActive($0.1) == 1 } }) { [weak self] in
            guard let self else { return }
            let missing = back.filter { CGDisplayIsActive($0.1) != 1 }
            let places = back.filter { CGDisplayIsActive($0.1) == 1 } + (builtIn.map { [$0] } ?? [])
            Self.restore(places)
            // One that didn't come back stays written down, for another try.
            let kept = missing.isEmpty ? nil : Record(gone: missing.map { saved, id in var kept = saved; kept.id = id; return kept },
                                                      builtIn: record.builtIn)
            self.record = kept
            _ = self.write(kept)
            self.settle(until: { Self.misplaced(places).isEmpty }, tries: 10) { [weak self] in
                guard let self else { return }
                self.changing = false
                self.publish()
                if !missing.isEmpty {
                    self.fail("An external display didn't come back. Try again, or unplug it and plug it in again.")
                } else if !Self.misplaced(places).isEmpty {
                    self.fail("The external display came back, but not where it was or not at its old resolution.")
                }
            }
        }
    }

    /// The displays changed: the built-in one went dark while it was the only
    /// one, so the external displays come back; otherwise the state is passed on.
    func displaysChanged() {
        if record != nil, !changing, Self.slots().map(Self.dark) == true { return connect() }
        publish()
    }

    /// After sleep macOS may connect the external displays again by itself:
    /// Built-in only holds, unless the built-in display isn't lit to take over.
    func woke() {
        guard var record, !changing, let calls = Self.calls, let slots = Self.slots() else { return publish() }
        guard slots.contains(where: { $0.builtIn && $0.active }) else { return connect() }
        var returned: [UInt32] = []
        for index in record.gone.indices {
            guard let slot = Self.slot(for: record.gone[index], in: slots) else { continue }
            record.gone[index].id = slot.id
            if slot.active { returned.append(slot.id) }
        }
        self.record = record
        _ = write(record)
        if !returned.isEmpty { Self.configure(returned, enabled: false, calls) }
        publish()
    }

    private func publish() {
        let now = state
        guard now != published else { return }
        published = now
        onChange?(now)
    }

    private func fail(_ message: String) {
        publish()
        onFailure?(message)
    }

    /// The record on disk, or none: true once it is there.
    private func write(_ record: Record?) -> Bool {
        guard let record else {
            try? FileManager.default.removeItem(at: file)
            return true
        }
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    /// Checks `done` every 0.2 s, `tries` times at most, then goes on either way.
    private func settle(until done: @escaping () -> Bool, tries: Int = 25, then next: @escaping () -> Void) {
        if done() || tries == 0 { return next() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.settle(until: done, tries: tries - 1, then: next)
        }
    }

    private static func saved(_ slot: Slot) -> Saved {
        let bounds = CGDisplayBounds(slot.id)
        return Saved(id: slot.id, identity: slot.identity, x: bounds.minX, y: bounds.minY,
                     modeID: CGDisplayCopyDisplayMode(slot.id)?.ioDisplayModeID ?? 0)
    }

    /// The displays not where they were, or not at their old resolution.
    private static func misplaced(_ places: [(Saved, UInt32)]) -> [(Saved, UInt32)] {
        places.filter { saved, id in
            CGDisplayBounds(id).origin != CGPoint(x: saved.x, y: saved.y)
                || (saved.modeID != 0 && CGDisplayCopyDisplayMode(id)?.ioDisplayModeID != saved.modeID)
        }
    }

    /// Every display back where it was, at its old resolution, in one configuration.
    private static func restore(_ places: [(Saved, UInt32)]) {
        let moved = misplaced(places)
        guard !moved.isEmpty else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        for (saved, id) in moved {
            CGConfigureDisplayOrigin(config, id, Int32(saved.x), Int32(saved.y))
            let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
            if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID != saved.modeID,
               let mode = modes.first(where: { $0.ioDisplayModeID == saved.modeID }) {
                CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
            }
        }
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    // MARK: - The window server

    private static let unsupported = "This Mac can't disconnect a display in software."
    private static let unreadable = "Term Screen Host couldn't read the Mac's display list. Try again."

    private typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private typealias DisplayList = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError

    /// The private calls, looked up by name: SkyLight's first, then the
    /// CoreGraphics names it also answers to. Apple silicon only: an Intel Mac
    /// leaves the display lit.
    private static let calls: (configure: ConfigureEnabled, list: DisplayList)? = {
        #if arch(arm64)
        let any = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        func symbol(_ names: String...) -> UnsafeMutableRawPointer? { names.lazy.compactMap { dlsym(any, $0) }.first }
        guard let configure = symbol("SLSConfigureDisplayEnabled", "CGSConfigureDisplayEnabled"),
              let list = symbol("SLSGetDisplayList", "CGSGetDisplayList") else { return nil }
        return (unsafeBitCast(configure, to: ConfigureEnabled.self), unsafeBitCast(list, to: DisplayList.self))
        #else
        return nil
        #endif
    }()

    /// Every display slot, disconnected ones too (the public lists leave those
    /// out); nil when the window server doesn't answer.
    private static func slots() -> [Slot]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        if let calls {
            guard calls.list(UInt32(ids.count), &ids, &count) == .success else { return nil }
        } else {
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        }
        return ids.prefix(Int(count)).map { id in
            Slot(id: id, identity: Identity(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id)),
                 builtIn: CGDisplayIsBuiltin(id) == 1, active: CGDisplayIsActive(id) == 1)
        }
    }

    /// One configuration for every display named, for this login session.
    private static func configure(_ ids: [UInt32], enabled: Bool, _ calls: (configure: ConfigureEnabled, list: DisplayList)) {
        guard !ids.isEmpty else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        for id in ids { _ = calls.configure(config, id, enabled) }
        CGCompleteDisplayConfiguration(config, .forSession)
    }
}
