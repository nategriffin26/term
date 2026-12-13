// Engine choice as Hex's keyboard makes it (HEXKeyboard/KeyboardParakeet.swift, KeyboardLocalDictation.swift) and Parakeet's download rule (HEXMobile/KeyboardParakeetDownload.swift), through `Dictation` with a controlled Parakeet and Apple Speech.
@testable import HexDictation
import os
import Synchronization
import XCTest

final class EngineChoiceTests: XCTestCase {
    private let second = [Float](repeating: 0, count: 16_000)
    private let preferences = DictationPreferences(style: .verbatim, cleanUp: false)

    func testParakeetTakesTheDictationOnceLoaded() async throws {
        let world = World(downloaded: true)
        let dictation = world.dictation()
        let before = try await dictate(dictation)
        XCTAssertEqual(before.engine, .appleSpeech, "nothing loaded before a prepare or dictate")

        dictation.request(.parakeetV2)
        let ready = try await wait(dictation, until: { $0.speechModel == .ready })
        XCTAssertEqual(ready.engine, .parakeetV2)
        let result = try await dictate(dictation)
        XCTAssertEqual(result.engine, .parakeetV2)
        XCTAssertEqual(result.heard, "parakeet words")
        XCTAssertEqual(result.words, timedWords("parakeet words"), "the engine's word times reach the result")
        XCTAssertEqual(world.parakeet.loads, 1)
        XCTAssertEqual(world.parakeet.downloads, 0, "already on the device")
    }

    func testADictationNeverWaitsForParakeetsFirstCompile() async throws {
        let world = World(downloaded: true)
        world.parakeet.loadGate = Gate()
        let dictation = world.dictation()
        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { $0.speechModel == .preparing })

        let during = try await dictate(dictation)
        XCTAssertEqual(during.engine, .appleSpeech, "Apple's speech recognition while Core ML compiles")
        XCTAssertEqual(during.heard, "apple words")
        XCTAssertEqual(during.words, timedWords("apple words"))

        world.parakeet.loadGate?.open()
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        let after = try await dictate(dictation)
        XCTAssertEqual(after.engine, .parakeetV2)
    }

    func testWhileParakeetTranscribesAnotherDictationGoesToApple() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()
        let gate = Gate()
        world.parakeet.transcribeGate = gate
        let (samples, preferences) = (second, preferences)
        let first = Task { try await dictation.dictate(samples, preferences: preferences) }
        try await world.parakeet.transcribing.wait()

        let second = try await dictate(dictation)
        XCTAssertEqual(second.engine, .appleSpeech, "one Parakeet transcription at a time")

        gate.open()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.engine, .parakeetV2)
        XCTAssertEqual(world.parakeet.transcriptions, 1)
    }

    func testParakeetHearingNothingOrFailingFallsBackToApple() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()

        world.parakeet.text = "  "
        let nothing = try await dictate(dictation)
        XCTAssertEqual(nothing.engine, .appleSpeech)
        XCTAssertEqual(nothing.heard, "apple words")

        world.parakeet.error = CocoaError(.featureUnsupported)
        let failed = try await dictate(dictation)
        XCTAssertEqual(failed.engine, .appleSpeech)

        world.parakeet.text = "back again"
        world.parakeet.error = nil
        let next = try await dictate(dictation)
        XCTAssertEqual(next.engine, .parakeetV2, "Parakeet stays loaded")
        XCTAssertEqual(next.heard, "back again")
    }

    /// Silence Parakeet heard is no failure because Apple's second listen can't run (its assets
    /// not installed yet, or the simulator); Parakeet failing still lets Apple's error out.
    func testParakeetsSilenceEndsQuietlyWhenAppleSpeechCantRun() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()
        await world.apple.fail(with: SpeechModelUnavailable(reason: .notOnThisDevice))

        world.parakeet.text = ""
        let silent = try await dictate(dictation)
        XCTAssertEqual(silent.text, "")
        XCTAssertEqual(silent.engine, .parakeetV2, "Parakeet's verdict")

        world.parakeet.error = CocoaError(.featureUnsupported)
        do {
            _ = try await dictate(dictation)
            XCTFail("neither engine could transcribe")
        } catch is SpeechModelUnavailable {}
    }

    func testUnderThreeTenthsOfASecondEndsQuietlyWithoutAnEngine() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()
        let tap = try await dictate(dictation, [Float](repeating: 0, count: 4_799))
        XCTAssertEqual(tap.text, "")
        XCTAssertEqual(tap.heard, "")
        XCTAssertEqual(tap.words, [])
        XCTAssertEqual(world.parakeet.transcriptions, 0)
        let appleCalls = await world.apple.calls
        XCTAssertEqual(appleCalls, 0)

        let word = try await dictate(dictation, [Float](repeating: 0, count: 4_800))
        XCTAssertEqual(word.heard, "parakeet words", "0.30 s can hold a word")
    }

    func testAppleHearingNothingEndsQuietlyAndOtherFailuresThrow() async throws {
        let world = World(downloaded: false)
        let dictation = world.dictation()

        await world.apple.fail(with: AppleSpeechTranscriber.TranscriberError.emptyTranscript)
        let silent = try await dictate(dictation)
        XCTAssertEqual(silent.text, "")
        XCTAssertEqual(silent.engine, .appleSpeech)

        await world.apple.fail(with: CancellationError())
        let cancelled = try await dictate(dictation)
        XCTAssertEqual(cancelled.text, "", "a cancel ends quietly too")

        await world.apple.fail(with: SpeechModelUnavailable(reason: .downloadFailed))
        do {
            _ = try await dictate(dictation)
            XCTFail("Apple Speech that can't transcribe throws")
        } catch {
            XCTAssertEqual(error.localizedDescription, "English speech didn't download. Check your connection.")
        }
    }

    func testUnloadFreesParakeetAndTheNextDictationLoadsItAgain() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()

        await dictation.unload()
        XCTAssertEqual(world.parakeet.releases, 1, "released by the time unload returns")
        let unloaded = await dictation.status()
        XCTAssertEqual(unloaded.speechModel, .downloaded)
        XCTAssertEqual(unloaded.engine, .appleSpeech)

        world.parakeet.loadGate = Gate()
        let meanwhile = try await dictate(dictation)
        XCTAssertEqual(meanwhile.engine, .appleSpeech, "the dictation doesn't wait for the load it started")
        _ = try await wait(dictation, until: { $0.speechModel == .preparing })
        world.parakeet.loadGate?.open()
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        XCTAssertEqual(world.parakeet.loads, 2)
    }

    func testAMemoryWarningReleasesParakeetOnceItsTranscriptionEndsAndHoldsOffReloads() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()
        let gate = Gate()
        world.parakeet.transcribeGate = gate
        let (samples, preferences) = (second, preferences)
        let running = Task { try await dictation.dictate(samples, preferences: preferences) }
        try await world.parakeet.transcribing.wait()

        await dictation.handleMemoryWarning()
        XCTAssertEqual(world.parakeet.releases, 0, "not while it transcribes")
        gate.open()
        let result = try await running.value
        XCTAssertEqual(result.engine, .parakeetV2, "the transcription under way finishes")
        _ = try await wait(dictation, until: { $0.speechModel == .downloaded })
        try await world.parakeet.released.wait()

        let soon = try await dictate(dictation)
        XCTAssertEqual(soon.engine, .appleSpeech)
        XCTAssertEqual(world.parakeet.loads, 1, "no reload within five minutes of a warning")

        world.clock.advance(by: .seconds(301))
        _ = try await dictate(dictation)
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        XCTAssertEqual(world.parakeet.loads, 2)
    }

    func testAppleSpeechAloneReleasesParakeetUntilParakeetIsPickedAgain() async throws {
        let world = World(downloaded: true)
        let dictation = try await world.readyDictation()

        dictation.request(.appleSpeech)
        let apple = try await dictate(dictation)
        XCTAssertEqual(apple.engine, .appleSpeech, "a dictate right after the prepare sees it")
        try await world.parakeet.released.wait()
        _ = try await dictate(dictation)
        XCTAssertEqual(world.parakeet.loads, 1, "dictating never loads Parakeet while Apple Speech is picked")

        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        let back = try await dictate(dictation)
        XCTAssertEqual(back.engine, .parakeetV2)
    }

    // MARK: - Download

    func testADownloadWaitsForWiFiAndStartsWhenItComes() async throws {
        let world = World(downloaded: false)
        let dictation = world.dictation()
        await dictation.networkChanged(unmetered: false)
        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { $0.speechModel == .notDownloaded(waitingFor: .wifi) })
        XCTAssertEqual(world.parakeet.downloads, 0)

        await dictation.networkChanged(unmetered: true)
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        XCTAssertEqual(world.parakeet.downloads, 1)
        XCTAssertEqual(world.parakeet.loads, 1, "loaded once it's on the device")
    }

    func testWiFiGoingStopsADownloadUnlessMobileDataIsAllowed() async throws {
        let world = World(downloaded: false)
        world.parakeet.downloadGate = Gate()
        let dictation = world.dictation()
        await dictation.networkChanged(unmetered: true)
        dictation.request(.parakeetV2)
        let half = try await wait(dictation, until: {
            if case .downloading(let received, let total) = $0.speechModel { received == total / 2 } else { false }
        })
        XCTAssertEqual(half.speechModel, .downloading(receivedBytes: FluidParakeet.bytes / 2, totalBytes: FluidParakeet.bytes))

        await dictation.networkChanged(unmetered: false)
        _ = try await wait(dictation, until: { $0.speechModel == .notDownloaded(waitingFor: .wifi) })
        try await world.parakeet.downloadCancelled.wait()

        // Use mobile data: the waiting download starts on cellular and keeps going when Wi-Fi drops.
        world.allowsCellular = true
        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { if case .downloading = $0.speechModel { true } else { false } })
        await dictation.networkChanged(unmetered: true)
        await dictation.networkChanged(unmetered: false)
        world.parakeet.downloadGate?.open()
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
        XCTAssertEqual(world.parakeet.downloads, 2, "the second picked up where the first stopped")
    }

    func testTooLittleSpaceWaits() async throws {
        let world = World(downloaded: false)
        world.freeBytes = 1_500_000_000
        let dictation = world.dictation()
        await dictation.networkChanged(unmetered: true)
        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { $0.speechModel == .notDownloaded(waitingFor: .space) })

        world.freeBytes = 3_000_000_000
        dictation.request(.parakeetV2)
        _ = try await wait(dictation, until: { $0.speechModel == .ready })
    }

    func testAnEngineThisDeviceCantRunIsNotTriedAgainButOtherFailuresAre() async throws {
        let world = World(downloaded: true)
        world.parakeet.loadError = ParakeetError.noNeuralEngine
        let dictation = world.dictation()
        dictation.request(.parakeetV2)
        let unavailable = try await wait(dictation, until: { if case .unavailable = $0.speechModel { true } else { false } })
        XCTAssertEqual(unavailable.speechModel, .unavailable(ParakeetError.noNeuralEngine.localizedDescription))
        dictation.request(.parakeetV2)
        _ = try await dictate(dictation)
        XCTAssertEqual(world.parakeet.loads, 1, "no Neural Engine: trying again won't help")

        let offEngine = World(downloaded: true)
        offEngine.parakeet.loadError = ParakeetError.notOnNeuralEngine
        let reloading = offEngine.dictation()
        reloading.request(.parakeetV2)
        _ = try await wait(reloading, until: { $0.speechModel == .failed(ParakeetError.notOnNeuralEngine.localizedDescription) })
        _ = try await dictate(reloading)
        XCTAssertEqual(offEngine.parakeet.loads, 1, "a dictation doesn't try a failed load again")
        offEngine.parakeet.loadError = nil
        reloading.request(.parakeetV2)
        _ = try await wait(reloading, until: { $0.speechModel == .ready })
        XCTAssertEqual(offEngine.parakeet.loads, 2, "a prepare (Try Again) does")

        let other = World(downloaded: false)
        other.parakeet.downloadError = ParakeetError.downloadFailed
        let retrying = other.dictation()
        await retrying.networkChanged(unmetered: true)
        retrying.request(.parakeetV2)
        _ = try await wait(retrying, until: { $0.speechModel == .failed(ParakeetError.downloadFailed.localizedDescription) })
        _ = try await dictate(retrying)
        XCTAssertEqual(other.parakeet.downloads, 1, "a dictation doesn't download")
        other.parakeet.downloadError = nil
        retrying.request(.parakeetV2)
        _ = try await wait(retrying, until: { $0.speechModel == .ready })
        XCTAssertEqual(other.parakeet.downloads, 2, "a prepare tries again")
    }

    // MARK: - Helpers

    private func wait(_ dictation: Dictation, until predicate: @escaping @Sendable (HexStatus) -> Bool) async throws -> HexStatus {
        try await status(of: dictation, until: predicate)
    }

    /// A dictation that must end within five seconds (a regression that waits for Parakeet
    /// fails here instead of hanging).
    private func dictate(_ dictation: Dictation, _ samples: [Float]? = nil) async throws -> DictationResult {
        let (samples, preferences) = (samples ?? second, preferences)
        return try await within("a dictation") { try await dictation.dictate(samples, preferences: preferences) }
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// `operation`'s result, or `TimedOut` after five seconds, without waiting for an operation
/// that never ends (it's left behind).
func within<T: Sendable>(_ what: String, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let answered = OSAllocatedUnfairLock(initialState: false)
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        @Sendable func answer(_ result: Result<T, Error>) {
            let first = answered.withLock { answered in
                defer { answered = true }
                return !answered
            }
            if first { continuation.resume(with: result) }
        }
        Task {
            do {
                answer(.success(try await operation()))
            } catch {
                answer(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            answer(.failure(TimedOut(description: "timed out waiting for \(what)")))
        }
    }
}

/// The first status that matches, within five seconds.
func status(of dictation: Dictation, until predicate: @escaping @Sendable (HexStatus) -> Bool) async throws -> HexStatus {
    do {
        return try await within("a status") {
            for await status in dictation.statusUpdates() where predicate(status) { return status }
            throw CancellationError()
        }
    } catch is TimedOut {
        throw TimedOut(description: "timed out; status is \(await dictation.status())")
    }
}

/// A switch a test opens.
final class Gate: Sendable {
    private let opened = Mutex(false)

    func open() { opened.withLock { $0 = true } }

    var isOpen: Bool { opened.withLock { $0 } }

    /// Waits until it's open; throws when the task is cancelled or after five seconds.
    func wait() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !isOpen {
            guard ContinuousClock.now < deadline else { throw TimedOut(description: "timed out at a gate") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// A clock the test moves.
final class TestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    var now: ContinuousClock.Instant { instant.withLock { $0 } }

    func advance(by duration: Duration) { instant.withLock { $0 += duration } }
}

/// A Parakeet whose download, load and transcriptions the test controls.
final class FakeParakeet: @unchecked Sendable {
    private let lock = NSLock()
    private var _downloaded: Bool
    private var _loads = 0
    private var _downloads = 0
    private var _releases = 0
    private var _transcriptions = 0
    private var _text = "parakeet words"
    private var _error: Error?
    private var _loadError: Error?
    private var _downloadError: Error?
    private var _loadGate: Gate?
    private var _transcribeGate: Gate?
    private var _downloadGate: Gate?
    /// Open once a transcription has started, a release has happened, or a download was cancelled.
    let transcribing = Gate()
    let released = Gate()
    let downloadCancelled = Gate()

    init(downloaded: Bool) {
        _downloaded = downloaded
    }

    private func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }

    var loads: Int { locked { _loads } }
    var downloads: Int { locked { _downloads } }
    var releases: Int { locked { _releases } }
    var transcriptions: Int { locked { _transcriptions } }
    var text: String { get { locked { _text } } set { locked { _text = newValue } } }
    var error: Error? { get { locked { _error } } set { locked { _error = newValue } } }
    var loadError: Error? { get { locked { _loadError } } set { locked { _loadError = newValue } } }
    var downloadError: Error? { get { locked { _downloadError } } set { locked { _downloadError = newValue } } }
    var loadGate: Gate? { get { locked { _loadGate } } set { locked { _loadGate = newValue } } }
    var transcribeGate: Gate? { get { locked { _transcribeGate } } set { locked { _transcribeGate = newValue } } }
    var downloadGate: Gate? { get { locked { _downloadGate } } set { locked { _downloadGate = newValue } } }

    var backend: DictationEnvironment.ParakeetBackend {
        DictationEnvironment.ParakeetBackend(
            isDownloaded: { self.locked { self._downloaded } },
            download: { progress in try await self.download(progress: progress) },
            load: { try await self.load() }
        )
    }

    private func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        locked { _downloads += 1 }
        if let error = downloadError { throw error }
        progress(0.5)
        if let gate = downloadGate {
            do {
                try await gate.wait()
            } catch {
                downloadCancelled.open()
                throw error
            }
        }
        progress(1)
        locked { _downloaded = true }
    }

    private func load() async throws -> any ParakeetRecognizer {
        locked { _loads += 1 }
        if let gate = loadGate {
            // Core ML's compile can't be cancelled.
            while !gate.isOpen { try? await Task.sleep(for: .milliseconds(2)) }
        }
        if let error = loadError { throw error }
        return Recognizer(parakeet: self)
    }

    fileprivate func transcribe() async throws -> Recognition {
        locked { _transcriptions += 1 }
        transcribing.open()
        if let gate = transcribeGate { try await gate.wait() }
        if let error { throw error }
        return Recognition(text: text, words: timedWords(text))
    }

    fileprivate func release() {
        locked { _releases += 1 }
        released.open()
    }

    private struct Recognizer: ParakeetRecognizer {
        let parakeet: FakeParakeet

        func transcribe(_ samples: [Float]) async throws -> Recognition {
            try await parakeet.transcribe()
        }

        func release() async {
            parakeet.release()
        }
    }
}

/// Each word of `text` a quarter second long, one after the other.
func timedWords(_ text: String) -> [DictationWord] {
    text.split(separator: " ").enumerated().map {
        DictationWord(text: String($0.element), start: Double($0.offset) * 0.25, end: Double($0.offset + 1) * 0.25)
    }
}

actor FakeApple: AppleTranscribing {
    private(set) var calls = 0
    private var failure: Error?

    func fail(with error: Error?) {
        failure = error
    }

    func prepare() async throws {}

    func transcribe(_ samples: [Float], hints: [String]) async throws -> Recognition {
        calls += 1
        if let failure { throw failure }
        return Recognition(text: "apple words", words: timedWords("apple words"))
    }

    func release() async {}
}

/// The device a test dictates on: its Parakeet, Apple Speech, clock, space and mobile data.
final class World: @unchecked Sendable {
    let parakeet: FakeParakeet
    let apple = FakeApple()
    let clock = TestClock()
    private let settings = Mutex((freeBytes: Int64(8_000_000_000), allowsCellular: false))

    var freeBytes: Int64 {
        get { settings.withLock { $0.freeBytes } }
        set { settings.withLock { $0.freeBytes = newValue } }
    }

    var allowsCellular: Bool {
        get { settings.withLock { $0.allowsCellular } }
        set { settings.withLock { $0.allowsCellular = newValue } }
    }

    init(downloaded: Bool) {
        parakeet = FakeParakeet(downloaded: downloaded)
    }

    func dictation() -> Dictation {
        Dictation(environment: DictationEnvironment(
            parakeet: parakeet.backend,
            apple: apple,
            tagger: DictationEnvironment.Tagger(
                prepare: {},
                state: { .notDownloaded(waitingFor: nil) },
                updates: { AsyncStream { $0.finish() } },
                unload: {}
            ),
            freeBytes: { self.freeBytes },
            allowsCellular: { self.allowsCellular },
            watchesSystem: false,
            now: { self.clock.now }
        ))
    }

    /// A dictation with V2 loaded.
    func readyDictation() async throws -> Dictation {
        let dictation = dictation()
        dictation.request(.parakeetV2)
        _ = try await status(of: dictation, until: { $0.speechModel == .ready })
        return dictation
    }
}
