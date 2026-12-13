// Ported from Hex ios/HEXMobile/ParakeetTranscriber.swift (download, load, transcribe) and HEXKeyboard/KeyboardParakeet.swift (the Neural Engine check, memory readings).
import CoreML
import Darwin
import FluidAudio
import Foundation

/// A loaded Parakeet: 16 kHz mono samples to its text and each word's time.
protocol ParakeetRecognizer: Sendable {
    func transcribe(_ samples: [Float]) async throws -> Recognition
    func release() async
}

enum ParakeetError: LocalizedError, Equatable {
    case downloadFailed
    /// An iPhone under 6 GB: loading Parakeet ended Hex on 4 GB iPhones.
    case deviceTooSmall
    case notEnoughMemory
    /// Two loads in a row ended the app (`ParakeetLoadGuard`).
    case setAside
    case noNeuralEngine
    case notOnNeuralEngine

    var errorDescription: String? {
        switch self {
        case .downloadFailed:
            "The speech model didn't download. Check your connection and try again."
        case .deviceTooSmall:
            "This iPhone doesn't have the memory for the speech model, so dictation uses Apple's speech recognition."
        case .notEnoughMemory:
            "Not enough memory for the speech model."
        case .setAside:
            "The app closed while loading the speech model. Close other apps, then try again."
        case .noNeuralEngine:
            "This device can't run the speech model, so dictation uses Apple's speech recognition."
        case .notOnNeuralEngine:
            "The speech model couldn't load on the Neural Engine, so dictation uses Apple's speech recognition."
        }
    }

    /// This device can't run it (`ModelState.unavailable`): trying again won't help.
    var isPermanent: Bool {
        switch self {
        case .deviceTooSmall, .noNeuralEngine: true
        case .downloadFailed, .notEnoughMemory, .setAside, .notOnNeuralEngine: false
        }
    }
}

/// FluidAudio's Parakeet TDT 0.6B v2 (Hex keyboard's engine): its download, its load on the
/// Neural Engine, and its transcription.
enum FluidParakeet {
    /// FluidAudio finds the files by the repo's folder name.
    static var directory: URL {
        HexModels.directory.appendingPathComponent(Repo.parakeetV2.folderName, isDirectory: true)
    }

    /// What the download weighs: the four models and vocabulary, about 464 MB.
    static let bytes: Int64 = 464_400_000

    /// How long the download may sit at one fraction before it stops waiting. Core ML's
    /// compile, after it, reports nothing and can't be cancelled, so it isn't watched.
    static let downloadStallLimit: Duration = .seconds(90)

    static func isDownloaded() -> Bool {
        SpeechModelStore.isComplete(directory)
    }

    /// FluidAudio's repo download, which resumes each file from its `.partial`; `progress`
    /// gets the share downloaded. Marks the folder complete once every file is there.
    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        #if os(iOS)
        // Loading it ended Hex on 4 GB iPhones; never download what can't load.
        guard fitsInMemory else { throw ParakeetError.deviceTooSmall }
        #endif
        let fraction = ProgressReading()
        SpeechModelStore.prepareRoot()
        let root = HexModels.directory
        do {
            try await StallWatch.run(
                limit: downloadStallLimit,
                progress: { fraction.value },
                operation: {
                    // FluidAudio's download reports 0–50%, leaving the rest for a compile.
                    try await ModelHub.download(.parakeetV2, to: root, progressHandler: { event in
                        fraction.value = event.fractionCompleted
                        progress(min(1, event.fractionCompleted * 2))
                    })
                    let vocabulary = directory.appendingPathComponent(ModelNames.ASR.vocabularyFile)
                    if !FileManager.default.fileExists(atPath: vocabulary.path) {
                        // The repo's listing brings it; this is for one that didn't.
                        let remoteVocabulary = try ModelRegistry.resolveModel(
                            Repo.parakeetV2.remotePath,
                            ModelNames.ASR.vocabularyFile
                        )
                        let data = try await ModelHub.fetchFile(
                            from: remoteVocabulary,
                            description: ModelNames.ASR.vocabularyFile
                        )
                        try data.write(to: vocabulary, options: .atomic)
                    }
                }
            )
            SpeechModelStore.markComplete(directory)
        } catch let error as DownloadError {
            // FluidAudio's descriptions carry Hugging Face paths and HTML; say it plainly.
            switch error {
            case .invalidResponse, .rateLimited, .downloadFailed, .htmlErrorResponse, .invalidArtifact, .stalled:
                throw ParakeetError.downloadFailed
            default:
                throw error
            }
        }
    }

    /// Loads it on the Neural Engine, or throws why it can't run there. The first load
    /// compiles it for this device (a minute or more on an iPhone); Core ML keeps that copy.
    static func load() async throws -> any ParakeetRecognizer {
        let check = Self.neuralEngineCheck
        guard check == .none || hasNeuralEngine else { throw ParakeetError.noNeuralEngine }
        #if os(iOS)
        guard fitsInMemory else { throw ParakeetError.deviceTooSmall }
        // Only the load, where iOS can end the app short of memory, counts for the guard.
        let loads = ParakeetLoadGuard(model: "hexdictation.parakeet")
        loads.noteLaunchOnce()
        guard !loads.lastLoadWasInterrupted else { throw ParakeetError.setAside }
        // Too little left to load it: the app would end, so it takes Apple's speech recognition.
        guard hasRoomToLoad(available: UInt64(max(0, os_proc_available_memory()))) else {
            loads.setAside()
            throw ParakeetError.notEnoughMemory
        }
        loads.begin()
        var loaded = false
        defer { loads.end(loaded: loaded) }
        #endif
        if check == .planFirst, !(await plansNeuralEngine()) {
            throw ParakeetError.notOnNeuralEngine
        }
        let neuralBefore = ProcessMemory.now().neural
        let recognizer = try await loadModels()
        if check == .memory {
            let after = ProcessMemory.now()
            if after.neural - neuralBefore < neuralEngineEvidence {
                // Released before the compute plan is read, so the encoder is never resident twice.
                await recognizer.release()
                guard after.neural == 0, await plansNeuralEngine() else {
                    throw ParakeetError.notOnNeuralEngine
                }
                let reloaded = try await loadModels()
                #if os(iOS)
                loaded = true
                #endif
                return reloaded
            }
        }
        #if os(iOS)
        loaded = true
        #endif
        return recognizer
    }

    /// The models as the app loads Parakeet: the preprocessor on the CPU, the rest on the CPU and
    /// Neural Engine, never the GPU (which iOS forbids in the background). `load` alone:
    /// `downloadAndLoad` loads (and on a first run compiles) every model once to check the
    /// download and again to return it.
    private static func loadModels() async throws -> any ParakeetRecognizer {
        let models = try await AsrModels.load(from: directory, version: .v2)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return TdtRecognizer(manager: manager)
    }

    /// Evidence the model is on the Neural Engine: the process's Neural Engine memory, which
    /// rose 468 MB for V2 in Hex's keyboard on an iPhone 17 Pro.
    static let neuralEngineEvidence = 100 << 20

    /// How a load proves it landed on the Neural Engine.
    private enum NeuralEngineCheck {
        /// Before iOS 27 an iPhone's Neural Engine memory doesn't show the model, so Core ML's
        /// compute plan is read before the load.
        case planFirst
        /// The process's Neural Engine memory rises by the model (438 MB for V2 on macOS 27),
        /// else the compute plan is read.
        case memory
        /// The simulator has no Neural Engine: Core ML runs Parakeet on the Mac's CPU, as in
        /// Hex's app there, so simulator runs exercise the real model.
        case none
    }

    private static var neuralEngineCheck: NeuralEngineCheck {
        #if targetEnvironment(simulator)
        .none
        #elseif os(iOS)
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 ? .planFirst : .memory
        #else
        .memory
        #endif
    }

    private static var hasNeuralEngine: Bool {
        MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
    }

    /// Whether Core ML puts most of the encoder's work on the Neural Engine.
    private static func plansNeuralEngine() async -> Bool {
        let configuration = AsrModels.defaultConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(
            contentsOf: directory.appendingPathComponent(ModelNames.ASR.encoderFile),
            configuration: configuration
        ), case .program(let program) = plan.modelStructure else { return false }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred { neural += weight }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 && neural / total >= 0.5
    }

    #if os(iOS)
    /// Whether this iPhone has the memory to load Parakeet: 6 GB iPhones report about
    /// 5.5 GB, 4 GB ones (iPhone 11, 12, 13) under 4 GB.
    static var fitsInMemory: Bool {
        ProcessInfo.processInfo.physicalMemory >= 5 << 30
    }

    /// What loading Parakeet V2 takes in Hex: its encoder is 425 MB on disk, 6-bit palettized,
    /// and 1.19 GB of 16-bit weights once Core ML compiles it, which an iPhone's Neural Engine
    /// holds unpacked before the A17; then the other three models and a first transcription.
    static let loadMemory: UInt64 = 1_400 << 20

    /// Whether `available` (`os_proc_available_memory`) leaves room to load it. 0 means iOS
    /// didn't say (the simulator).
    static func hasRoomToLoad(available: UInt64) -> Bool {
        available == 0 || available >= loadMemory
    }
    #endif
}

/// FluidAudio's TDT decoder, with a fresh decoder state for each dictation.
private struct TdtRecognizer: ParakeetRecognizer {
    let manager: AsrManager

    func transcribe(_ samples: [Float]) async throws -> Recognition {
        let layers = await manager.decoderLayerCount
        var state = TdtDecoderState.make(decoderLayers: layers)
        let result = try await manager.transcribe(samples, decoderState: &state)
        // The token timings are SentencePiece pieces; FluidAudio writes their boundary marker as a leading space.
        let pieces = (result.tokenTimings ?? []).map {
            SpokenWords.Piece(text: $0.token, start: $0.startTime, end: $0.endTime)
        }
        return Recognition(text: result.text, words: SpokenWords.merge(pieces))
    }

    func release() async {
        await manager.cleanup()
    }
}

/// The process's memory as the system limits it.
struct ProcessMemory: Sendable, CustomStringConvertible {
    let footprint: Int
    /// What iOS leaves before it ends the app (`os_proc_available_memory`); 0 on the Mac.
    let available: Int
    /// The Neural Engine's memory for this process, outside the footprint.
    let neural: Int

    static func now() -> ProcessMemory {
        #if os(iOS)
        let available = os_proc_available_memory()
        #else
        let available = 0
        #endif
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return ProcessMemory(footprint: 0, available: available, neural: 0) }
        return ProcessMemory(
            footprint: Int(info.phys_footprint),
            available: available,
            neural: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
        )
    }

    var description: String {
        String(
            format: "[footprint %.0f MB, available %.0f MB, neural %.0f MB]",
            Double(footprint) / 1_048_576, Double(available) / 1_048_576, Double(neural) / 1_048_576
        )
    }
}
