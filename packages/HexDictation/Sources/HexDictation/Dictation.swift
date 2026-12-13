// Ported from Hex ios/HEXKeyboard/KeyboardParakeet.swift and KeyboardLocalDictation.swift (which engine takes a dictation, memory warnings), HEXMobile/KeyboardParakeetDownload.swift (when the download starts and stops) and HEXShared/EmptyCapture.swift.
import Foundation
import Network
import os
import Synchronization
#if os(iOS)
import UIKit
#endif

/// What `Dictation` uses for Parakeet, Apple Speech and the cleanup tagger; tests swap them out.
struct DictationEnvironment: Sendable {
    struct ParakeetBackend: Sendable {
        var isDownloaded: @Sendable () -> Bool
        var download: @Sendable (_ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
        var load: @Sendable () async throws -> any ParakeetRecognizer
    }

    struct Tagger: Sendable {
        var prepare: @Sendable () -> Void
        var state: @Sendable () async -> ModelState
        var updates: @Sendable () -> AsyncStream<ModelState>
        var unload: @Sendable () async -> Void
    }

    var parakeet: ParakeetBackend
    var apple: any AppleTranscribing
    var tagger: Tagger
    var freeBytes: @Sendable () -> Int64?
    var allowsCellular: @Sendable () -> Bool
    /// Watches the connection and iOS memory warnings; tests report them by hand.
    var watchesSystem: Bool
    var now: @Sendable () -> ContinuousClock.Instant

    static let live = DictationEnvironment(
        parakeet: ParakeetBackend(
            isDownloaded: FluidParakeet.isDownloaded,
            download: FluidParakeet.download,
            load: FluidParakeet.load
        ),
        apple: AppleSpeechTranscriber(),
        tagger: Tagger(
            prepare: { CleanupTagger.prepare() },
            state: { await CleanupTagger.state() },
            updates: { CleanupTagger.stateUpdates() },
            unload: { await CleanupTagger.unload() }
        ),
        freeBytes: {
            SpeechModelStore.prepareRoot()
            return ParakeetDownload.freeBytes()
        },
        allowsCellular: { HexModels.allowsCellular },
        watchesSystem: true,
        now: { ContinuousClock.now }
    )
}

/// A dictation with nothing in it ends quietly, with no error: a capture too short to hold a
/// word, a transcript with no words, or a cancel.
enum EmptyCapture {
    /// Shorter than this is a tap, not speech.
    static let minimumDuration: TimeInterval = 0.30
    static let sampleRate = 16_000.0

    static func isTooShort(samples: Int) -> Bool {
        Double(samples) / sampleRate < minimumDuration
    }

    /// Errors that mean nothing was said, or that the caller stopped it.
    static func endsQuietly(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return (error as? NoSpeechError)?.meansNoSpeech ?? false
    }
}

/// A speech engine's error, which can say it heard no words.
protocol NoSpeechError: Error {
    var meansNoSpeech: Bool { get }
}

/// Dictation from samples to text, as Hex's keyboard does it: Parakeet when it is loaded on
/// the Neural Engine and no other transcription runs, Apple's speech recognition otherwise, never
/// waiting for Parakeet's first compile; then Hex's pipeline. It owns Parakeet's download and
/// load, and tells listeners each change of what Settings shows.
actor Dictation {
    static let shared = Dictation(environment: .live)

    /// After a memory warning, no new load for this long; Apple's speech recognition meanwhile.
    static let reloadAfterWarning: Duration = .seconds(300)

    private static let log = Logger(subsystem: "HexDictation", category: "engines")

    private let environment: DictationEnvironment
    /// The engine the last `prepare(engine:)` asked for, not yet applied: read by the next
    /// call into the actor, so a dictate after a prepare always sees it.
    private let requested = Mutex<SpeechEngineKind?>(nil)

    /// False after `prepare(engine: .appleSpeech)`: every dictation goes to Apple Speech.
    private var usesParakeet = true
    /// Parakeet V2's download and load.
    private var speechState: ModelState
    private var loaded: (any ParakeetRecognizer)?
    /// The download and load under way; `workID` tells a stale one it was cancelled.
    private var work: Task<Void, Never>?
    private var workID = 0
    private var isTranscribing = false
    private var releasesAfterTranscription = false
    /// The last Parakeet let go: a load waits for it, so the model is never resident twice and
    /// the load's Neural Engine reading counts only itself.
    private var releasing: Task<Void, Never>?
    private var memoryWarnedAt: ContinuousClock.Instant?
    /// Whether the connection lets a download start by itself; nil until the monitor says.
    private var unmetered: Bool?
    private var watching = false
    private var monitor: NWPathMonitor?

    private var taggerState: ModelState = .notDownloaded(waitingFor: nil)
    private var taggerWatch: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<HexStatus>.Continuation] = [:]
    private var published: HexStatus?

    init(environment: DictationEnvironment) {
        self.environment = environment
        speechState = environment.parakeet.isDownloaded() ? .downloaded : .notDownloaded(waitingFor: nil)
    }

    // MARK: - Facade

    /// `HexDictation.prepare(engine:)`: recorded at once, applied in the background.
    nonisolated func request(_ engine: SpeechEngineKind) {
        requested.withLock { $0 = engine }
        Task { await applyRequest() }
    }

    func dictate(_ samples: [Float], preferences: DictationPreferences) async throws -> DictationResult {
        applyRequest()
        startWatching()
        // A downloaded Parakeet that isn't loaded (after `unload` or a memory warning) loads
        // again in the background; this dictation doesn't wait for it.
        if speechState == .downloaded { prepareParakeet() }
        if preferences.cleanUp { environment.tagger.prepare() }
        guard !EmptyCapture.isTooShort(samples: samples.count) else {
            return DictationResult(text: "", heard: "", engine: nextEngine, transcribeSeconds: 0, cleanupSeconds: 0, taggerRan: false)
        }
        let clock = ContinuousClock()
        let started = clock.now
        let engine: SpeechEngineKind
        let heard: String
        let words: [DictationWord]
        let parakeet = await transcribeWithParakeet(samples)
        if case .heard(let recognition) = parakeet {
            (engine, heard, words) = (.parakeetV2, recognition.text, recognition.words)
        } else {
            do {
                let recognition = try await environment.apple.transcribe(samples, hints: preferences.recognitionHints)
                (heard, words) = (recognition.text, recognition.words)
            } catch {
                // Parakeet heard no words: Apple's second listen not being able to run is no
                // failure of a silent dictation.
                if case .heardNothing = parakeet {
                    Self.log.info("dictation: parakeet heard nothing, apple couldn't run: \(error, privacy: .public)")
                    return DictationResult(
                        text: "", heard: "", engine: .parakeetV2,
                        transcribeSeconds: (clock.now - started).seconds, cleanupSeconds: 0, taggerRan: false
                    )
                }
                guard EmptyCapture.endsQuietly(error) else { throw error }
                return DictationResult(
                    text: "", heard: "", engine: .appleSpeech,
                    transcribeSeconds: (clock.now - started).seconds, cleanupSeconds: 0, taggerRan: false
                )
            }
            engine = .appleSpeech
        }
        let transcribed = clock.now
        let output = await HexPipeline(preferences: preferences).run(heard, engine: engine)
        return DictationResult(
            text: output.text,
            heard: heard,
            words: words,
            engine: engine,
            transcribeSeconds: (transcribed - started).seconds,
            cleanupSeconds: (clock.now - transcribed).seconds,
            taggerRan: output.taggerRan
        )
    }

    func status() async -> HexStatus {
        applyRequest()
        return HexStatus(engine: nextEngine, speechModel: speechState, cleanupModel: await environment.tagger.state())
    }

    nonisolated func statusUpdates() -> AsyncStream<HexStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: HexStatus.self, bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        continuation.onTermination = { _ in
            Task { await self.removeListener(id) }
        }
        Task { await addListener(id, continuation) }
        return stream
    }

    /// Frees Parakeet, Apple Speech's readied analyzer and the tagger. A download keeps going.
    func unload() async {
        applyRequest()
        if case .preparing = speechState {
            cancelWork()
            setSpeechState(.downloaded)
        }
        releaseParakeet()
        await environment.apple.release()
        await environment.tagger.unload()
        // Freed by the time it returns (unless a transcription still holds it: then it goes as
        // that ends).
        await releasing?.value
    }

    // MARK: - Engine choice

    /// The engine the next dictation uses.
    private var nextEngine: SpeechEngineKind {
        usesParakeet && loaded != nil ? .parakeetV2 : .appleSpeech
    }

    /// What Parakeet made of a dictation. Anything but `heard` goes to Apple's speech recognition.
    private enum ParakeetOutcome {
        case heard(Recognition)
        case heardNothing
        /// Parakeet didn't take it: not in use, not loaded yet, another transcription running, or an error.
        case notTaken
    }

    private func transcribeWithParakeet(_ samples: [Float]) async -> ParakeetOutcome {
        guard usesParakeet, let loaded else { return .notTaken }
        guard !isTranscribing else {
            Self.log.info("dictation engine=apple (another transcription running)")
            return .notTaken
        }
        isTranscribing = true
        defer { finishTranscription() }
        do {
            let recognition = try await loaded.transcribe(samples)
            let text = recognition.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                Self.log.info("dictation engine=apple (parakeet heard nothing)")
                return .heardNothing
            }
            return .heard(Recognition(text: text, words: recognition.words))
        } catch {
            Self.log.error("dictation engine=apple (parakeet failed: \(error, privacy: .public))")
            return .notTaken
        }
    }

    private func finishTranscription() {
        isTranscribing = false
        if releasesAfterTranscription {
            releasesAfterTranscription = false
            releaseParakeet()
        }
    }

    // MARK: - Preparing

    private func applyRequest() {
        guard let engine = requested.withLock({ value -> SpeechEngineKind? in
            defer { value = nil }
            return value
        }) else { return }
        startWatching()
        switch engine {
        case .parakeetV2:
            usesParakeet = true
            // Asked for by hand: a failed load or download gets another try.
            if case .failed = speechState {
                setSpeechState(environment.parakeet.isDownloaded() ? .downloaded : .notDownloaded(waitingFor: nil))
            }
            prepareParakeet()
        case .appleSpeech:
            usesParakeet = false
            if work != nil {
                // Its download stops (the files resume) and a load in flight is let go.
                cancelWork()
                setSpeechState(environment.parakeet.isDownloaded() ? .downloaded : .notDownloaded(waitingFor: nil))
            }
            releaseParakeet()
        }
        let apple = environment.apple
        Task {
            do {
                try await apple.prepare()
            } catch {
                Self.log.error("apple speech not ready: \(error, privacy: .public)")
            }
        }
        environment.tagger.prepare()
        publish()
    }

    /// Downloads Parakeet where the rule lets it, and loads it once it's on the device.
    private func prepareParakeet() {
        guard usesParakeet, work == nil, loaded == nil else { return }
        // The device can't run it; trying again won't change that.
        if case .unavailable = speechState { return }
        if let warned = memoryWarnedAt, environment.now() - warned < Self.reloadAfterWarning { return }
        if environment.parakeet.isDownloaded() {
            start(downloads: false)
            return
        }
        if let wait = ParakeetDownload.hold(
            unmetered: unmetered,
            freeBytes: environment.freeBytes(),
            allowsCellular: environment.allowsCellular()
        ) {
            setSpeechState(.notDownloaded(waitingFor: wait))
            return
        }
        start(downloads: true)
    }

    private func start(downloads: Bool) {
        workID += 1
        let id = workID
        setSpeechState(downloads ? .downloading(receivedBytes: 0, totalBytes: FluidParakeet.bytes) : .preparing)
        work = Task { await self.run(downloads: downloads, id: id) }
    }

    private func run(downloads: Bool, id: Int) async {
        let backend = environment.parakeet
        do {
            if downloads {
                let throttle = ProgressThrottle()
                try await backend.download { fraction in
                    guard throttle.passes(fraction) else { return }
                    Task { await self.downloaded(fraction, id: id) }
                }
                guard id == workID else { return }
                setSpeechState(.preparing)
            }
            await releasing?.value
            let clock = ContinuousClock()
            let started = clock.now
            let recognizer = try await backend.load()
            guard id == workID else {
                // Cancelled while Core ML compiled, which can't be stopped: let it go.
                await recognizer.release()
                return
            }
            work = nil
            loaded = recognizer
            Self.log.info("parakeet loaded in \((clock.now - started).seconds, privacy: .public) s \(ProcessMemory.now(), privacy: .public)")
            setSpeechState(.ready)
        } catch {
            guard id == workID else { return }
            work = nil
            Self.log.error("parakeet not ready: \(error, privacy: .public)")
            let message = error.localizedDescription
            setSpeechState((error as? ParakeetError)?.isPermanent == true ? .unavailable(message) : .failed(message))
        }
    }

    private func downloaded(_ fraction: Double, id: Int) {
        guard id == workID, case .downloading(let received, let total) = speechState else { return }
        let bytes = Int64(fraction * Double(total))
        guard bytes > received else { return }
        setSpeechState(.downloading(receivedBytes: bytes, totalBytes: total))
    }

    private func cancelWork() {
        work?.cancel()
        work = nil
        workID += 1
    }

    /// Lets Parakeet go, now or once its transcription ends.
    private func releaseParakeet() {
        guard let current = loaded else { return }
        if isTranscribing {
            releasesAfterTranscription = true
            return
        }
        loaded = nil
        let previous = releasing
        releasing = Task {
            await previous?.value
            await current.release()
            Self.log.info("parakeet released \(ProcessMemory.now(), privacy: .public)")
        }
        if speechState == .ready { setSpeechState(.downloaded) }
    }

    // MARK: - System

    private func startWatching() {
        guard environment.watchesSystem, !watching else { return }
        watching = true
        monitor = ParakeetDownload.watch { unmetered in
            Task { await self.networkChanged(unmetered: unmetered) }
        }
        #if os(iOS)
        // Registered for the app's life (`Dictation.shared` never goes).
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in
            Task { await self.handleMemoryWarning() }
        }
        #endif
        startTaggerWatch()
    }

    /// Wi-Fi coming back starts a download that waited for it; Wi-Fi going stops one (its
    /// files resume) unless mobile data is allowed.
    func networkChanged(unmetered: Bool) {
        let before = self.unmetered
        self.unmetered = unmetered
        guard unmetered != before else { return }
        if unmetered {
            if speechState == .notDownloaded(waitingFor: .wifi) { prepareParakeet() }
        } else if case .downloading = speechState, !environment.allowsCellular() {
            cancelWork()
            setSpeechState(.notDownloaded(waitingFor: .wifi))
        }
    }

    /// iOS warned the app about memory: Parakeet goes, now or once its transcription ends, a
    /// load in flight is dropped, and no new load starts for `reloadAfterWarning`.
    func handleMemoryWarning() {
        memoryWarnedAt = environment.now()
        if case .preparing = speechState {
            cancelWork()
            setSpeechState(.downloaded)
        }
        releaseParakeet()
    }

    // MARK: - Status

    private func setSpeechState(_ state: ModelState) {
        guard state != speechState else { return }
        speechState = state
        publish()
    }

    private func publish() {
        guard !listeners.isEmpty else { return }
        let status = HexStatus(engine: nextEngine, speechModel: speechState, cleanupModel: taggerState)
        guard status != published else { return }
        published = status
        for listener in listeners.values { listener.yield(status) }
    }

    private func addListener(_ id: UUID, _ continuation: AsyncStream<HexStatus>.Continuation) async {
        startTaggerWatch()
        listeners[id] = continuation
        taggerState = await environment.tagger.state()
        let status = HexStatus(engine: nextEngine, speechModel: speechState, cleanupModel: taggerState)
        published = status
        continuation.yield(status)
    }

    private func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    private func startTaggerWatch() {
        guard taggerWatch == nil else { return }
        let updates = environment.tagger.updates()
        taggerWatch = Task {
            for await state in updates {
                self.taggerChanged(state)
            }
        }
    }

    private func taggerChanged(_ state: ModelState) {
        taggerState = state
        publish()
    }
}

/// Lets a download's progress through at most ten times a second, and always at its end.
private final class ProgressThrottle: Sendable {
    private let last = Mutex<ContinuousClock.Instant?>(nil)

    func passes(_ fraction: Double) -> Bool {
        let now = ContinuousClock.now
        return last.withLock { last in
            guard fraction >= 1 || last.map({ now - $0 >= .milliseconds(100) }) ?? true else { return false }
            last = now
            return true
        }
    }
}

extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
