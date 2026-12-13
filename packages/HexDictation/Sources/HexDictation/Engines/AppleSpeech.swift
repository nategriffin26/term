// Ported from Hex ios/HEXMobile/AppleSpeechTranscriber.swift, HEXShared/AppleSpeechModule.swift (AppleSpeechModule, AppleSpeechAssets, SpeechSegments) and HEXShared/SpeechModelInstall.swift (the install order).
import AVFAudio
import CoreMedia
import Foundation
import Network
import Speech
import os

/// Apple Speech's side of a dictation, swapped out in tests.
protocol AppleTranscribing: Sendable {
    /// Installs the speech assets and readies an analyzer; joins one already running.
    func prepare() async throws
    /// 16 kHz mono samples to Apple's text and each word's time, with `hints` as its contextual strings.
    func transcribe(_ samples: [Float], hints: [String]) async throws -> Recognition
    /// Drops the analyzer readied for the next dictation.
    func release() async
}

/// The language Apple Speech dictates and the module it uses: `SpeechTranscriber`, or
/// `DictationTranscriber` where `SpeechTranscriber`'s model isn't on this device.
struct SpeechLanguage: Equatable, Sendable {
    enum Module: String, Sendable {
        case speech
        case dictation
    }

    let locale: Locale
    let module: Module

    var identifier: String { locale.identifier(.bcp47) }
}

/// A language Apple Speech's model can't be got for on this device.
struct SpeechModelUnavailable: LocalizedError, Equatable {
    enum Reason: Equatable, Sendable {
        /// Neither Apple Speech module installs it here, though the device is online.
        case notOnThisDevice
        /// The download failed or stalled while offline or on a bad connection.
        case downloadFailed
    }

    let reason: Reason

    var errorDescription: String? {
        switch reason {
        case .downloadFailed: "English speech didn't download. Check your connection."
        case .notOnThisDevice: "English isn't available for dictation on this device yet."
        }
    }
}

/// Apple's on-device speech recognition (`SpeechAnalyzer`) for US English. Never asks for
/// Speech Recognition access: that permission is for `SFSpeechRecognizer`; `SpeechAnalyzer`
/// runs without it (Hex, TestFlight build 51, iOS 27.0.1).
actor AppleSpeechTranscriber: AppleTranscribing {
    enum TranscriberError: LocalizedError, NoSpeechError {
        case emptyTranscript
        case unavailable

        var errorDescription: String? {
            switch self {
            case .emptyTranscript: "No speech heard."
            case .unavailable: "Apple's speech recognition can't dictate English on this device."
            }
        }

        var meansNoSpeech: Bool { self == .emptyTranscript }
    }

    static let locale = Locale(identifier: "en-US")
    /// How long one Apple Speech step may wait before giving up on it: the speech daemon can
    /// stop answering, and no step may hold a preparation forever.
    static let stepStallLimit: Duration = .seconds(60)

    private var installed: (language: SpeechLanguage, format: AVAudioFormat)?
    private var preparing: Task<Void, Error>?
    /// An analyzer readied for the next dictation, which then discards it.
    private var prepared: (analyzer: SpeechAnalyzer, module: AppleSpeechModule)?

    func prepare() async throws {
        if installed != nil, prepared != nil { return }
        if let preparing { return try await preparing.value }
        let task = Task { try await self.install() }
        preparing = task
        defer { preparing = nil }
        try await task.value
    }

    private func install() async throws {
        if installed == nil {
            guard let picked = await Self.resolve() else { throw TranscriberError.unavailable }
            // Best effort: a reservation it can't get (over Apple's limit) doesn't stop the
            // download, and one that never answers is skipped.
            try? await SpeechModelDeadline.run(Self.stepStallLimit) {
                await AppleSpeechAssets.reserve(picked.locale)
            }
            // `SpeechTranscriber`'s model, else the same language's on `DictationTranscriber`;
            // a download that stops moving ends instead of waiting forever.
            let language = try await AppleSpeechAssets.install(picked)
            // The analyzer takes 16-bit integer samples (`AnalyzerInput` traps on anything else);
            // no format means its model isn't usable here (the simulator says "Model not available").
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [AppleSpeechModule(language).module]
            ), format.commonFormat == .pcmFormatInt16 else {
                throw TranscriberError.unavailable
            }
            installed = (language, format)
        }
        guard prepared == nil, let installed else { return }
        let module = AppleSpeechModule(installed.language)
        let analyzer = Self.makeAnalyzer(module: module)
        try await analyzer.prepareToAnalyze(in: installed.format)
        prepared = (analyzer, module)
    }

    func transcribe(_ samples: [Float], hints: [String]) async throws -> Recognition {
        if installed == nil { try await prepare() }
        guard let installed else { throw TranscriberError.unavailable }

        // Each analyzer handles one dictation and is then discarded, so a context cannot leak
        // into a later dictation with an empty list.
        let module: AppleSpeechModule
        let analyzer: SpeechAnalyzer
        if let prepared {
            (analyzer, module) = prepared
            self.prepared = nil
        } else {
            module = AppleSpeechModule(installed.language)
            analyzer = Self.makeAnalyzer(module: module)
        }
        let buffer = try Self.buffer(samples, in: installed.format)

        // Custom vocabulary, best effort.
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
        }

        let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        feed.yield(AnalyzerInput(buffer: buffer))
        feed.finish()
        async let recognition = module.finalRecognition()
        try await analyzer.start(inputSequence: input)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let heard = try await recognition
        guard !heard.text.isEmpty else { throw TranscriberError.emptyTranscript }
        return heard
    }

    func release() {
        prepared = nil
    }

    private static func makeAnalyzer(module: AppleSpeechModule) -> SpeechAnalyzer {
        SpeechAnalyzer(
            modules: [module.module],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        )
    }

    /// `SpeechTranscriber`'s US English where this device has it, else `DictationTranscriber`'s.
    private static func resolve() async -> SpeechLanguage? {
        if SpeechTranscriber.isAvailable, let found = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return SpeechLanguage(locale: found, module: .speech)
        }
        guard let found = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        return SpeechLanguage(locale: found, module: .dictation)
    }

    /// The samples (16 kHz mono Float32) in the analyzer's format.
    private static func buffer(_ samples: [Float], in format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let count = AVAudioFrameCount(samples.count)
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else {
            throw TranscriberError.unavailable
        }
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = count
        guard let converter = AVAudioConverter(from: source, to: format),
              let output = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount((Double(count) * format.sampleRate / 16_000).rounded(.up)) + 1
              ) else {
            throw TranscriberError.unavailable
        }
        let fed = OSAllocatedUnfairLock(initialState: false)
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            let first = fed.withLock { fed in
                defer { fed = true }
                return !fed
            }
            status.pointee = first ? .haveData : .endOfStream
            return first ? input : nil
        }
        if let conversionError { throw conversionError }
        return output
    }
}

/// One dictation's Apple Speech module: `SpeechTranscriber` or `DictationTranscriber`.
enum AppleSpeechModule: Sendable {
    case speech(SpeechTranscriber)
    case dictation(DictationTranscriber)

    init(_ language: SpeechLanguage) {
        switch language.module {
        case .speech:
            let preset = SpeechTranscriber.Preset.transcription
            self = .speech(SpeechTranscriber(
                locale: language.locale,
                transcriptionOptions: preset.transcriptionOptions,
                reportingOptions: preset.reportingOptions,
                attributeOptions: preset.attributeOptions.union([.audioTimeRange])
            ))
        case .dictation:
            // Punctuated, without the short-form hint: dictations run up to a minute.
            let preset = DictationTranscriber.Preset.longDictation
            self = .dictation(DictationTranscriber(
                locale: language.locale,
                contentHints: preset.contentHints,
                transcriptionOptions: preset.transcriptionOptions,
                reportingOptions: preset.reportingOptions,
                attributeOptions: preset.attributeOptions.union([.audioTimeRange])
            ))
        }
    }

    var module: any SpeechModule {
        switch self {
        case .speech(let transcriber): transcriber
        case .dictation(let transcriber): transcriber
        }
    }

    /// The final results back to back, as Apple writes them, once the analyzer has finished,
    /// with the time of each run of text (`audioTimeRange`, which the modules above ask for).
    /// (Hex's comma between unpunctuated Chinese or Japanese segments is left out: this
    /// dictates English.)
    func finalRecognition() async throws -> Recognition {
        var transcript = ""
        var pieces: [SpokenWords.Piece] = []
        switch self {
        case .speech(let transcriber):
            for try await result in transcriber.results where result.isFinal {
                transcript += String(result.text.characters)
                Self.append(result.text, to: &pieces)
            }
        case .dictation(let transcriber):
            for try await result in transcriber.results where result.isFinal {
                transcript += String(result.text.characters)
                Self.append(result.text, to: &pieces)
            }
        }
        return Recognition(text: transcript.trimmingCharacters(in: .whitespacesAndNewlines), words: SpokenWords.merge(pieces))
    }

    /// One piece per run; a run without a time range (spaces between words) takes no time.
    private static func append(_ text: AttributedString, to pieces: inout [SpokenWords.Piece]) {
        for run in text.runs {
            let characters = String(text[run.range].characters)
            if let range = run.audioTimeRange {
                pieces.append(SpokenWords.Piece(text: characters, start: range.start.seconds, end: range.end.seconds))
            } else {
                let now = pieces.last?.end ?? 0
                pieces.append(SpokenWords.Piece(text: characters, start: now, end: now))
            }
        }
    }
}

/// Apple Speech's model downloads.
enum AppleSpeechAssets {
    enum Availability: Equatable, Sendable {
        case installed
        case downloadable
        case unsupported
    }

    /// How long a download may sit at the same fraction, or an Apple call go unanswered,
    /// before it stops waiting.
    static let stallLimit: Duration = .seconds(60)

    /// Installs `language`'s model, or the same language's on `DictationTranscriber` when
    /// `SpeechTranscriber`'s won't install (Apple lists some languages whose
    /// `SpeechTranscriber` asset never arrives), and returns the language it installed.
    static func install(_ language: SpeechLanguage) async throws -> SpeechLanguage {
        var attempts = [language]
        if language.module == .speech {
            // Apple's modules answer from the speech daemon, which can stop answering: no step
            // may hold the preparation forever.
            let equivalent = try await SpeechModelDeadline.run(stallLimit) {
                await DictationTranscriber.supportedLocale(equivalentTo: language.locale)
            }
            if let equivalent {
                attempts.append(SpeechLanguage(locale: equivalent, module: .dictation))
            }
        }
        var downloadable = false
        var stalled = false
        for attempt in attempts {
            try Task.checkCancellation()
            let availability = try await SpeechModelDeadline.run(stallLimit) { await status(attempt) }
            switch availability {
            case .installed:
                return attempt
            case .unsupported:
                continue
            case .downloadable:
                downloadable = true
            }
            do {
                let fraction = ProgressReading()
                try await StallWatch.run(limit: stallLimit, progress: { fraction.value }) {
                    try await download(attempt) { fraction.value = $0 }
                }
                // The check after a download is Apple's too, and just as silent.
                let afterDownload = try await SpeechModelDeadline.run(stallLimit) { await status(attempt) }
                if afterDownload == .installed {
                    return attempt
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as SpeechModelUnresponsive {
                // A daemon that stopped answering won't answer the next module either.
                throw error
            } catch {
                if error is StallWatch.Stalled { stalled = true }
            }
        }
        if downloadable {
            let online = try await SpeechModelDeadline.run(stallLimit) { await isOnline() }
            if stalled || !online {
                throw SpeechModelUnavailable(reason: .downloadFailed)
            }
        }
        throw SpeechModelUnavailable(reason: .notOnThisDevice)
    }

    private static func status(_ language: SpeechLanguage) async -> Availability {
        switch await AssetInventory.status(forModules: [AppleSpeechModule(language).module]) {
        case .installed: .installed
        case .unsupported: .unsupported
        default: .downloadable
        }
    }

    private static func download(_ language: SpeechLanguage, progress: @escaping @Sendable (Double) -> Void) async throws {
        let module = AppleSpeechModule(language)
        await reserve(language.locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module.module]) else {
            return
        }
        let watched = request.progress
        let monitor = Task {
            while !Task.isCancelled {
                progress(watched.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { monitor.cancel() }
        try await withTaskCancellationHandler {
            try await request.downloadAndInstall()
        } onCancel: {
            watched.cancel()
        }
    }

    /// Reserves `locale`'s assets, first releasing others when the app already holds
    /// `AssetInventory.maximumReservedLocales` (the limit shrinks with free storage). Best
    /// effort: without a reservation the download still runs, or fails with its own reason.
    /// Never released: dictation is US English only.
    static func reserve(_ locale: Locale) async {
        let key = locale.identifier(.bcp47)
        var reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier(.bcp47) == key }) else { return }
        let limit = AssetInventory.maximumReservedLocales
        while reserved.count >= max(1, limit), let oldest = reserved.first {
            reserved.removeFirst()
            _ = await AssetInventory.release(reservedLocale: oldest)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    /// Whether the device has a usable network path right now.
    private static func isOnline() async -> Bool {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<NWPath.Status, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                let first = answered.withLock { answered in
                    defer { answered = true }
                    return !answered
                }
                if first { continuation.resume(returning: path.status) }
            }
            monitor.start(queue: DispatchQueue(label: "HexDictation.speech.path"))
        }
        return status == .satisfied
    }
}
