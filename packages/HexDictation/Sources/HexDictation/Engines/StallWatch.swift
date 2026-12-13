// Ported from Hex ios/HEXShared/SpeechModelInstall.swift (StallWatch, ProgressReading) and SpeechModelUnresponsive.swift.
import Foundation

/// Ends an operation whose progress stopped moving instead of waiting on it forever: after
/// `limit` at the same value it cancels the operation and throws `Stalled` without waiting
/// for it to notice. A nil reading pauses the watch (a step that reports nothing, such as
/// compiling a model, which can't be cancelled anyway). Time while iOS had the app suspended
/// doesn't count: a poll that comes back far later than asked restarts the wait.
enum StallWatch {
    struct Stalled: LocalizedError {
        var errorDescription: String? { "The download stopped. Check your connection and try again." }
    }

    /// How much later than asked a poll may come back before the wait counts as suspended.
    static let suspensionGap: Duration = .seconds(5)

    static func run<T: Sendable>(
        limit: Duration,
        poll: Duration = .milliseconds(250),
        progress: @escaping @Sendable () -> Double?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let outcome = StallOutcome<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                outcome.attach(continuation)
                let work = Task {
                    do {
                        outcome.finish(.success(try await operation()))
                    } catch {
                        outcome.finish(.failure(error))
                    }
                }
                outcome.attach(work)
                Task {
                    let clock = ContinuousClock()
                    var last = progress()
                    var since = clock.now
                    var polled = since
                    while !outcome.isFinished {
                        try? await Task.sleep(for: poll)
                        let tick = clock.now
                        let resumed = tick - polled > poll + suspensionGap
                        polled = tick
                        let now = progress()
                        if now == nil || now != last || resumed {
                            last = now
                            since = tick
                        } else if tick - since >= limit {
                            work.cancel()
                            outcome.finish(.failure(Stalled()))
                            return
                        }
                    }
                }
            }
        } onCancel: {
            outcome.cancel()
        }
    }
}

/// The first result `StallWatch` gets wins; later ones are dropped.
private final class StallOutcome<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var done = false
    private var work: Task<Void, Never>?

    var isFinished: Bool { lock.withLock { done } }

    func attach(_ continuation: CheckedContinuation<T, Error>) {
        let ready: Result<T, Error>? = lock.withLock {
            if let pending {
                self.pending = nil
                return pending
            }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    func attach(_ work: Task<Void, Never>) {
        let finished = lock.withLock {
            self.work = work
            return done
        }
        if finished { work.cancel() }
    }

    func finish(_ result: Result<T, Error>) {
        let target: CheckedContinuation<T, Error>? = lock.withLock {
            guard !done else { return nil }
            done = true
            guard let continuation else {
                pending = result
                return nil
            }
            self.continuation = nil
            return continuation
        }
        target?.resume(with: result)
    }

    func cancel() {
        let running = lock.withLock { work }
        running?.cancel()
        finish(.failure(CancellationError()))
    }
}

/// A progress fraction written by one task and read by another.
final class ProgressReading: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Double = 0

    var value: Double {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Preparation never answered: a Speech call that never returns, rather than a download that
/// stopped.
struct SpeechModelUnresponsive: LocalizedError {
    var errorDescription: String? { "The speech model isn't ready. Try again." }
}

/// Runs one Apple step under `StallWatch`'s deadline, which doesn't count time iOS has the app
/// suspended, and reports it as `SpeechModelUnresponsive` instead of a stopped download. The
/// step reports no progress of its own, so the whole wait is bounded.
enum SpeechModelDeadline {
    static func run<T: Sendable>(
        _ limit: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await StallWatch.run(
                limit: limit,
                progress: { () -> Double? in 0 },
                operation: operation
            )
        } catch is StallWatch.Stalled {
            throw SpeechModelUnresponsive()
        }
    }
}
