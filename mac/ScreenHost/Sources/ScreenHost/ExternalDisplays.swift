import AppKit
import CoreGraphics
import os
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

    /// The window server's side of the switch: SkyLight on this Mac, a stand-in in tests.
    struct WindowServer {
        /// Every display slot, disconnected ones too; nil when the window server doesn't answer.
        var slots: () -> [Slot]?
        var isActive: (UInt32) -> Bool
        /// Where a display sits and the mode ID of its resolution.
        var place: (UInt32) -> (origin: CGPoint, modeID: Int32)
        /// Lights (true) or darkens the displays named, in one configuration for the login session.
        var enable: ([UInt32], Bool) -> Void
        /// Puts each display back where it was saved, at its saved resolution, in one configuration.
        var restore: ([(Saved, UInt32)]) -> Void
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
    private let server: WindowServer?
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "term-screen-host", category: "displays")

    /// `server` is nil on a Mac that can't disconnect a display in software.
    init(file: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".term/external-displays.json"),
         server: WindowServer? = .skyLight) {
        self.file = file
        self.server = server
        if let data = try? Data(contentsOf: file) { record = try? JSONDecoder().decode(Record.self, from: data) }
    }

    var state: ScreenWire.ExternalDisplayState {
        let slots = server?.slots() ?? []
        let lit = slots.contains { $0.builtIn && $0.active }
        let available = server != nil && (record != nil || (lit && !Self.disconnectable(slots).isEmpty))
        return .init(connected: record == nil, available: available, changing: changing)
    }

    /// A client's Built-in only (false) or All displays (true). A request that
    /// can't start now, because another is under way or the displays already
    /// are that way, still answers with the state: the client waits on one.
    func request(connected: Bool) {
        Self.log.notice("request connected=\(connected, privacy: .public) changing=\(self.changing, privacy: .public) recorded=\(self.record != nil, privacy: .public)")
        let before = published
        if connected { connect() } else { disconnect() }
        if published == before { onChange?(state) }
    }

    /// Built-in only: every external display goes, once its place and resolution are written down.
    func disconnect() {
        guard !changing, record == nil else { return }
        guard let server else { return fail(Self.unsupported) }
        guard let slots = server.slots() else { return fail(Self.unreadable) }
        let targets = Self.disconnectable(slots)
        guard !targets.isEmpty, let builtIn = slots.first(where: { $0.builtIn && $0.active }) else {
            return fail("There is no external display to disconnect, or the built-in display is off.")
        }
        let next = Record(gone: targets.map { saved($0, server) }, builtIn: saved(builtIn, server))
        // Unwritten, they stay: a host that dies while they are gone connects them again on its next start.
        guard write(next) else { return fail("Term Screen Host couldn't write down where the displays sit, so they stay connected.") }
        record = next
        changing = true
        publish()
        Self.log.notice("disconnect displays=\(targets.map(\.id), privacy: .public)")
        server.enable(targets.map(\.id), false)
        settle(until: { targets.allSatisfy { !server.isActive($0.id) } }) { [weak self] in
            guard let self else { return }
            self.changing = false
            let stayed = targets.contains { server.isActive($0.id) }
            Self.log.notice("disconnected stayed=\(stayed, privacy: .public)")
            if stayed || server.slots().map(Self.dark) == true {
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
        guard let server else { return fail(Self.unsupported) }
        // Unread, the record stays for another try: an unreadable list is no proof a display is unplugged.
        guard let slots = server.slots() else { return fail(Self.unreadable) }
        // An external display unplugged meanwhile has nothing to come back to.
        let back = record.gone.compactMap { saved in Self.slot(for: saved, in: slots).map { (saved, $0.id) } }
        let builtIn = Self.slot(for: record.builtIn, in: slots).map { (record.builtIn, $0.id) }
        changing = true
        publish()
        Self.log.notice("connect displays=\(back.map(\.1), privacy: .public)")
        server.enable(back.map(\.1), true)
        // The window server's answer can be an error while the display does come back: its state decides.
        settle(until: { back.allSatisfy { server.isActive($0.1) } }) { [weak self] in
            guard let self else { return }
            let missing = back.filter { !server.isActive($0.1) }
            let places = back.filter { server.isActive($0.1) } + (builtIn.map { [$0] } ?? [])
            server.restore(self.misplaced(places, server))
            // One that didn't come back stays written down, for another try.
            let kept = missing.isEmpty ? nil : Record(gone: missing.map { saved, id in var kept = saved; kept.id = id; return kept },
                                                      builtIn: record.builtIn)
            self.record = kept
            _ = self.write(kept)
            self.settle(until: { self.misplaced(places, server).isEmpty }, tries: 10) { [weak self] in
                guard let self else { return }
                self.changing = false
                let moved = self.misplaced(places, server)
                Self.log.notice("connected missing=\(missing.map(\.1), privacy: .public) misplaced=\(moved.map(\.1), privacy: .public)")
                self.publish()
                if !missing.isEmpty {
                    self.fail("An external display didn't come back. Try again, or unplug it and plug it in again.")
                } else if !moved.isEmpty {
                    self.fail("The external display came back, but not where it was or not at its old resolution.")
                }
            }
        }
    }

    /// The displays changed: the built-in one went dark while it was the only
    /// one, so the external displays come back; otherwise the state is passed on.
    func displaysChanged() {
        if record != nil, !changing, server?.slots().map(Self.dark) == true { return connect() }
        publish()
    }

    /// After sleep macOS may connect the external displays again by itself:
    /// Built-in only holds, unless the built-in display isn't lit to take over.
    func woke() {
        guard var record, !changing, let server, let slots = server.slots() else { return publish() }
        guard slots.contains(where: { $0.builtIn && $0.active }) else { return connect() }
        var returned: [UInt32] = []
        for index in record.gone.indices {
            guard let slot = Self.slot(for: record.gone[index], in: slots) else { continue }
            record.gone[index].id = slot.id
            if slot.active { returned.append(slot.id) }
        }
        self.record = record
        _ = write(record)
        if !returned.isEmpty { server.enable(returned, false) }
        publish()
    }

    private func publish() {
        let now = state
        guard now != published else { return }
        published = now
        onChange?(now)
    }

    private func fail(_ message: String) {
        Self.log.notice("failed: \(message, privacy: .public)")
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

    private func saved(_ slot: Slot, _ server: WindowServer) -> Saved {
        let place = server.place(slot.id)
        return Saved(id: slot.id, identity: slot.identity, x: place.origin.x, y: place.origin.y, modeID: place.modeID)
    }

    /// The displays not where they were, or not at their old resolution.
    private func misplaced(_ places: [(Saved, UInt32)], _ server: WindowServer) -> [(Saved, UInt32)] {
        places.filter { saved, id in
            let place = server.place(id)
            return place.origin != CGPoint(x: saved.x, y: saved.y) || (saved.modeID != 0 && place.modeID != saved.modeID)
        }
    }

    private static let unsupported = "This Mac can't disconnect a display in software."
    private static let unreadable = "Term Screen Host couldn't read the Mac's display list. Try again."
}

extension ExternalDisplays.WindowServer {
    /// SkyLight's private calls, looked up by name (then the CoreGraphics
    /// names they also answer to), with CoreGraphics for places and modes.
    /// Apple silicon only: nil on an Intel Mac, which leaves the display lit.
    static let skyLight: Self? = {
        #if arch(arm64)
        typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
        typealias DisplayList = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
        let any = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        func symbol(_ names: String...) -> UnsafeMutableRawPointer? { names.lazy.compactMap { dlsym(any, $0) }.first }
        guard let configureSymbol = symbol("SLSConfigureDisplayEnabled", "CGSConfigureDisplayEnabled"),
              let listSymbol = symbol("SLSGetDisplayList", "CGSGetDisplayList") else { return nil }
        let configure = unsafeBitCast(configureSymbol, to: ConfigureEnabled.self)
        let list = unsafeBitCast(listSymbol, to: DisplayList.self)
        return Self(
            slots: {
                var ids = [CGDirectDisplayID](repeating: 0, count: 32)
                var count: UInt32 = 0
                guard list(UInt32(ids.count), &ids, &count) == .success else { return nil }
                return ids.prefix(Int(count)).map { id in
                    ExternalDisplays.Slot(id: id, identity: .init(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                                                                  serial: CGDisplaySerialNumber(id)),
                                          builtIn: CGDisplayIsBuiltin(id) == 1, active: CGDisplayIsActive(id) == 1)
                }
            },
            isActive: { CGDisplayIsActive($0) == 1 },
            place: { (CGDisplayBounds($0).origin, CGDisplayCopyDisplayMode($0)?.ioDisplayModeID ?? 0) },
            enable: { ids, enabled in
                guard !ids.isEmpty else { return }
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return }
                for id in ids { _ = configure(config, id, enabled) }
                CGCompleteDisplayConfiguration(config, .forSession)
            },
            restore: { moved in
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
            })
        #else
        return nil
        #endif
    }()
}
