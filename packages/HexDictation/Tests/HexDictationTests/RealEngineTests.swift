// The real engines on this Mac: Parakeet V2 on its Neural Engine when it is downloaded
// (`hexdict prepare`), and Apple Speech where its en-US model is on the Mac.
#if os(macOS)
import AVFAudio
@testable import HexDictation
import Speech
import XCTest

final class RealEngineTests: XCTestCase {
    /// Apple Speech hears `say`'s speech, through the conversion to its 16-bit format. Runs only
    /// where the model is on the Mac, so it never downloads. (An app's unreserved locale reads
    /// as not installed, so it's reserved first, as the transcriber does.)
    func testAppleSpeechTranscribesWhereItsModelIsInstalled() async throws {
        await AppleSpeechAssets.reserve(AppleSpeechTranscriber.locale)
        let module = SpeechTranscriber(locale: AppleSpeechTranscriber.locale, preset: .transcription)
        let installed = await AssetInventory.status(forModules: [module]) == .installed
        try XCTSkipUnless(installed, "Apple Speech's en-US model isn't on this Mac")
        let apple = AppleSpeechTranscriber()
        try await apple.prepare()
        let heard = try await apple.transcribe(try speech("Dictation goes straight into the terminal on my phone."), hints: ["Quillbrook"])
        XCTAssertTrue(heard.text.lowercased().contains("terminal on my phone"), heard.text)
        assertTimed(heard.words, spelling: heard.text)
    }

    /// Speech `say` writes to a file (nothing plays): downloaded V2 loads on the Neural Engine,
    /// takes the dictation, hears the words, and lets go at unload.
    func testDownloadedParakeetV2TranscribesOnTheNeuralEngine() async throws {
        try XCTSkipUnless(FluidParakeet.isDownloaded(), "Parakeet V2 isn't under \(HexModels.directory.path); run hexdict prepare")
        let samples = try speech("Dictation goes straight into the terminal on my phone.")
        let apple = FakeApple()
        let dictation = Dictation(environment: DictationEnvironment(
            parakeet: DictationEnvironment.live.parakeet,
            apple: apple,
            tagger: DictationEnvironment.Tagger(
                prepare: {},
                state: { .notDownloaded(waitingFor: nil) },
                updates: { AsyncStream { $0.finish() } },
                unload: {}
            ),
            freeBytes: { nil },
            allowsCellular: { false },
            watchesSystem: false,
            now: { ContinuousClock.now }
        ))
        dictation.request(.parakeetV2)
        for await status in dictation.statusUpdates() {
            if case .failed(let message) = status.speechModel { return XCTFail(message) }
            if status.speechModel == .ready { break }
        }
        let neural = ProcessMemory.now().neural
        XCTAssertGreaterThan(neural, FluidParakeet.neuralEngineEvidence, "on the Neural Engine")

        let result = try await dictation.dictate(samples, preferences: DictationPreferences(style: .verbatim, cleanUp: false))
        XCTAssertEqual(result.engine, .parakeetV2)
        XCTAssertTrue(result.heard.lowercased().contains("terminal on my phone"), result.heard)
        assertTimed(result.words, spelling: result.heard)
        let appleCalls = await apple.calls
        XCTAssertEqual(appleCalls, 0)

        await dictation.unload()
        let unloaded = await dictation.status()
        XCTAssertEqual(unloaded.speechModel, .downloaded)
        XCTAssertEqual(unloaded.engine, .appleSpeech)
    }

    /// The words are `text`'s words, in order, each after the one before it and inside the audio.
    private func assertTimed(_ words: [DictationWord], spelling text: String) {
        XCTAssertEqual(words.map(\.text).joined(separator: " "), text.split(separator: " ").joined(separator: " "))
        var previousStart = 0.0
        for word in words {
            XCTAssertGreaterThanOrEqual(word.start, previousStart, "\(word)")
            XCTAssertGreaterThanOrEqual(word.end, word.start, "\(word)")
            previousStart = word.start
        }
        XCTAssertLessThan(words.last?.end ?? 0, 8, "a three-second sentence")
    }

    /// `text` spoken by `say` into a 16 kHz mono file, as samples.
    private func speech(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hexdictation-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        try XCTSkipUnless(say.terminationStatus == 0, "say couldn't write speech")
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
#endif
