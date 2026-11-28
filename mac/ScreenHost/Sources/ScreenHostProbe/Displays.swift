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
    try connection.send(.externalDisplays, ScreenWire.ExternalDisplaysRequest(connected: connected))
    try connection.wait(10) { connection.displayStates.last.map { $0.connected == connected && !$0.changing } ?? false }
    try connection.wait(5) { !connection.displayLists.isEmpty }
    try require(connection.failure == nil, connection.failure ?? "")
    print(String(format: "switched connected=%@ seconds=%.2f", connected ? "true" : "false", ProcessInfo.processInfo.systemUptime - start))
}
