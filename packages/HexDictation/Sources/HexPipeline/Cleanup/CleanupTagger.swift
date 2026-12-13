// The package's face for Hex's ios/HEXMobile/CleanupV3/CleanupV3Engine.swift and CleanupV3Download.swift.
import Foundation

/// Hex's cleanup tagger, CleanupTaggerV3.1 (English Clean up what I say): its model's download
/// and load. `HexPipeline.run` calls it; apps call `prepare`, read the state and `unload`.
public enum CleanupTagger {
    /// Downloads the model when it isn't on the device (`HexModels`'s rule: Wi-Fi unless mobile
    /// data is allowed; a download that waits for Wi-Fi starts by itself when it arrives), checks
    /// its pinned size and SHA-256, compiles it once per package hash, and loads it. Idempotent,
    /// and never blocks: the state follows it. Call it again after allowing mobile data.
    public static func prepare() {
        CleanupV3Engine.shared.prepare()
    }

    public static func state() async -> ModelState {
        CleanupV3Engine.shared.download.current
    }

    /// The current state, then each change, until the caller stops listening.
    public static func stateUpdates() -> AsyncStream<ModelState> {
        CleanupV3Engine.shared.download.updates()
    }

    /// Frees the model (memory warning, idle, Clean up what I say switched off); it stays on the
    /// device, `.downloaded`, and the next `prepare` or dictation loads it again. On iOS a memory
    /// warning unloads it by itself.
    public static func unload() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            CleanupV3Engine.shared.unload { continuation.resume() }
        }
    }
}
