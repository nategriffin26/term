import HexPipeline
import XCTest

final class MovedContainerTests: XCTestCase {
    /// Dec 24 2026: the Term Tests simulator held 9 GB of compiled copies, one set per install.
    func testAnInstallDropsTheOldCompiledCopiesAndARelaunchKeepsThem() throws {
        let caches = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "moved-container-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: caches)
            defaults.removePersistentDomain(forName: suite)
        }
        let compiled = caches.appending(path: "dev.term/com.apple.e5rt.e5bundlecache/24A1/KEY")
        let other = caches.appending(path: "dev.term/fsCachedData")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        func compile() throws { try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true) }
        func launch(in container: String) { HexModels.dropCopiesOfAMovedContainer(caches: caches, container: container, defaults: defaults) }
        func kept(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        try compile()
        launch(in: "/A")
        XCTAssertFalse(kept(compiled), "copies from before this check existed")
        try compile()
        launch(in: "/A")
        XCTAssertTrue(kept(compiled), "a relaunch keeps the copy it will load")
        launch(in: "/B")
        XCTAssertFalse(kept(compiled), "an install moved the container")
        XCTAssertTrue(kept(other), "the app's other caches stay")
    }
}
