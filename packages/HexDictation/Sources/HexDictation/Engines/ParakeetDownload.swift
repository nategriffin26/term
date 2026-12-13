// Ported from Hex ios/HEXMobile/KeyboardParakeetDownload.swift (the download rule, SpeechModelDownloadNetwork's watch) and HEXShared/SpeechModelStore.swift.
import Foundation
import Network

/// When Parakeet downloads by itself: on Wi-Fi or wired (`HexModels.isUnmetered`), unless
/// mobile data is allowed (`HexModels.allowsCellular`, Hex's Use mobile data), and with 2 GB free.
enum ParakeetDownload {
    /// Free space it waits for: the model and Core ML's compiled copy, with room to spare.
    static let freeSpaceNeeded: Int64 = 2_000_000_000

    /// What holds the download back now, nil once it may start: a connection that isn't
    /// cellular, a hotspot or Low Data Mode (unless mobile data is allowed), and
    /// `freeSpaceNeeded` free. A connection not known yet waits for Wi-Fi; space the system
    /// doesn't report doesn't hold it.
    static func hold(unmetered: Bool?, freeBytes: Int64?, allowsCellular: Bool) -> DownloadWait? {
        guard unmetered == true || allowsCellular else { return .wifi }
        if let freeBytes, freeBytes < freeSpaceNeeded { return .space }
        return nil
    }

    /// Free space on the volume holding the models.
    static func freeBytes() -> Int64? {
        try? HexModels.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Reports each change of connection (unmetered or not), the first one included.
    static func watch(_ report: @escaping @Sendable (Bool) -> Void) -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in report(HexModels.isUnmetered(path)) }
        monitor.start(queue: DispatchQueue(label: "HexDictation.network", qos: .utility))
        return monitor
    }
}

/// Where the package keeps Parakeet's Core ML files (`HexModels.directory`). Each folder is
/// marked complete once every file is on disk, and only a marked folder loads.
enum SpeechModelStore {
    static let completeMarker = ".hex-complete"

    /// Every file of the model in `directory` is on disk.
    static func isComplete(_ directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(completeMarker).path)
    }

    static func markComplete(_ directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        FileManager.default.createFile(atPath: directory.appendingPathComponent(completeMarker).path, contents: Data())
    }

    /// Creates the models folder, out of backups (the models download again).
    static func prepareRoot() {
        var folder = HexModels.directory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }
}
