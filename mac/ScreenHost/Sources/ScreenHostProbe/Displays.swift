import Foundation
import ScreenProtocol

/// Built-in only (`--displays off`) or All displays (`--displays on`), asked
/// of the host as Term asks: done once the host says so and the display list follows.
func switchDisplays(_ connection: Connection, connected: Bool) throws {
    try connection.wait(2) { !connection.displayStates.isEmpty }
    let before = connection.displayStates.last!
    try require(before.available, "The host can't switch the external displays now")
    try require(before.connected != connected, "The external displays are already \(connected ? "connected" : "disconnected")")
    let start = ProcessInfo.processInfo.systemUptime
    let lists = connection.displayLists.count
    try connection.send(.externalDisplays, ScreenWire.ExternalDisplaysRequest(connected: connected))
    try connection.wait(10) { connection.displayStates.last.map { $0.connected == connected && !$0.changing } ?? false }
    try connection.wait(5) { connection.displayLists.count > lists }
    try require(connection.failure == nil, connection.failure ?? "")
    print(String(format: "switched connected=%@ seconds=%.2f", connected ? "true" : "false", ProcessInfo.processInfo.systemUptime - start))
}

/// `--displays cycle`: fold mode's view of a toggle. Watches the built-in
/// display alone, switches Built-in only and back `cycles` times, and after
/// each switch requires the built-in display's picture to keep arriving.
func cycleDisplays(_ connection: Connection, welcome: ScreenWire.Welcome, cycles: Int) throws {
    guard let builtIn = welcome.displays.first(where: { $0.name.localizedCaseInsensitiveContains("built-in") }) ?? welcome.displays.first(where: \.isMain)
    else { throw ProbeError(message: "No built-in display") }
    try connection.send(.watch, ScreenWire.Watch(displays: [builtIn.id]))
    try connection.wait(10) { (connection.counts[builtIn.id] ?? 0) > 0 }
    var connected = connection.displayStates.last?.connected ?? true
    for cycle in 1...(cycles * 2) {
        connected.toggle()
        try switchDisplays(connection, connected: connected)
        let frames = connection.counts[builtIn.id] ?? 0
        let start = ProcessInfo.processInfo.systemUptime
        // A key frame asked for, so a still picture sends one too.
        try connection.send(.keyframe, ScreenWire.KeyframeRequest(display: builtIn.id))
        do {
            try connection.wait(4) { (connection.counts[builtIn.id] ?? 0) > frames }
        } catch {
            throw ProbeError(message: "Switch \(cycle): no picture of display \(builtIn.id) for 4 s after it")
        }
        print(String(format: "switch=%d connected=%@ first_frame_s=%.2f", cycle, connected ? "true" : "false",
                     ProcessInfo.processInfo.systemUptime - start))
    }
}
