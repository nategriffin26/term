// Ported from Hex ios/HEXMobile/CleanupV3/CleanupV3Download.swift (its state and its wait for Wi-Fi; the Settings row is the apps').
import Foundation
import Network
import Synchronization

/// The cleanup model's download, for Settings › Dictation › Clean up what I say: where the
/// model stands (`ModelState`), and whether its download waits for Wi-Fi.
///
/// The model downloads in the background the first time English cleanup runs or is prepared
/// (`CleanupV3Engine`), but that download waits for Wi-Fi unless `HexModels.allowsCellular` is
/// on. The state says which it is waiting for instead of leaving a switch reading On with
/// nothing behind it, and the download starts by itself once Wi-Fi arrives.
nonisolated final class CleanupV3Download: Sendable {
    private struct State {
        var model: ModelState
        var observers: [UUID: AsyncStream<ModelState>.Continuation] = [:]
        /// Watches the connection while the download waits for Wi-Fi.
        var monitor: NWPathMonitor?
    }

    private let state: Mutex<State>

    init(_ model: ModelState) {
        state = Mutex(State(model: model))
    }

    var current: ModelState {
        state.withLock { $0.model }
    }

    /// A state other than waiting for Wi-Fi ends that wait.
    func set(_ model: ModelState) {
        let ended: NWPathMonitor? = state.withLock { state in
            guard state.model != model else { return nil }
            state.model = model
            for observer in state.observers.values {
                observer.yield(model)
            }
            guard model != .notDownloaded(waitingFor: .wifi) else { return nil }
            defer { state.monitor = nil }
            return state.monitor
        }
        ended?.cancel()
    }

    /// The current state, then each change, until the caller stops listening.
    func updates() -> AsyncStream<ModelState> {
        let (stream, continuation) = AsyncStream.makeStream(of: ModelState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        state.withLock { state in
            continuation.yield(state.model)
            state.observers[id] = continuation
        }
        return stream
    }

    /// Waits for Wi-Fi (or mobile data allowed later, through another `prepare`): once the
    /// connection may download, `retry` starts the download that waited.
    func waitForWiFi(then retry: @escaping @Sendable () -> Void) {
        set(.notDownloaded(waitingFor: .wifi))
        let monitor = NWPathMonitor()
        let watching = state.withLock { state in
            guard state.monitor == nil, state.model == .notDownloaded(waitingFor: .wifi) else { return false }
            state.monitor = monitor
            return true
        }
        guard watching else { return }
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, HexModels.isUnmetered(path) else { return }
            let wasWaiting = self.state.withLock { state in
                guard state.monitor === monitor else { return false }
                state.monitor = nil
                return true
            }
            monitor.cancel()
            if wasWaiting {
                retry()
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }
}
