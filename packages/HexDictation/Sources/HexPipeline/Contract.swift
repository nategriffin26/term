import Foundation
import Synchronization

// The types every part of the package and every app agree on. The pipeline (Pipeline/, Cleanup/)
// turns a speech model's text into the text Hex inserts; the engines (Engines/) turn 16 kHz mono
// samples into a speech model's text; `HexDictation` (HexDictation.swift) runs one after the other.

/// Hex's four styles (`TranscriptFormatter`): Polished by default.
public enum DictationStyle: String, Codable, CaseIterable, Sendable {
    /// Full sentences: fillers trimmed, each sentence capitalized and ended.
    case polished
    /// Texting: sentences may start lowercase, "i", no final full stop on a short message.
    case casual
    /// Short lines, a bulleted list for several sentences or spoken "bullet"/"new line".
    case notes
    /// As the speech model wrote it.
    case verbatim
}

/// What a dictation does with the speech model's text, Hex's Settings › Dictation switches with
/// Hex's defaults. Apps snapshot it when a dictation stops.
public struct DictationPreferences: Codable, Equatable, Sendable {
    public var style: DictationStyle
    /// Format lists ("first … second …", "bullet …", "new line").
    public var formatLists: Bool
    /// Spoken punctuation ("comma", "question mark", "open quote … close quote").
    public var spokenPunctuation: Bool
    /// Numbers as digits ("twenty five" → 25).
    public var numbersAsDigits: Bool
    /// Clean up what I say: English runs Hex's cleanup tagger (CleanupTaggerV3.1) once it is
    /// downloaded, Spanish, German and Norwegian Hex's word rules.
    public var cleanUp: Bool
    /// Custom vocabulary: names and phrases written exactly as listed, sound-alikes included.
    public var vocabulary: [String]
    /// Everything lowercased after the style.
    public var lowercase: Bool
    /// Off, no line ends with a full stop ("?" and "!" stay).
    public var endsWithPeriod: Bool

    public init(
        style: DictationStyle = .polished,
        formatLists: Bool = true,
        spokenPunctuation: Bool = true,
        numbersAsDigits: Bool = true,
        cleanUp: Bool = true,
        vocabulary: [String] = [],
        lowercase: Bool = false,
        endsWithPeriod: Bool = true
    ) {
        self.style = style
        self.formatLists = formatLists
        self.spokenPunctuation = spokenPunctuation
        self.numbersAsDigits = numbersAsDigits
        self.cleanUp = cleanUp
        self.vocabulary = vocabulary
        self.lowercase = lowercase
        self.endsWithPeriod = endsWithPeriod
    }
}

/// The speech engine a transcript came from. Hex's cleanup tagger reads Parakeet's and Apple's
/// text with different policies (`parakeet`, `apple`).
public enum SpeechEngineKind: String, Codable, Sendable {
    /// NVIDIA Parakeet TDT 0.6B v2 through FluidAudio, on the Neural Engine: Hex keyboard's engine.
    case parakeetV2
    /// Apple's SpeechAnalyzer (`SpeechTranscriber`), while Parakeet isn't ready or can't run.
    case appleSpeech

    /// The tagger's ASR family.
    public var cleanupFamily: String {
        switch self {
        case .parakeetV2: "parakeet"
        case .appleSpeech: "apple"
        }
    }
}

/// One word the speech model wrote, with where it sits in the audio.
public struct DictationWord: Sendable, Equatable, Codable {
    /// As the speech model wrote it, punctuation attached ("phone.").
    public var text: String
    /// Seconds from the first sample.
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// One dictation's text and where its time went.
public struct DictationResult: Sendable, Equatable {
    /// What to insert.
    public var text: String
    /// What the speech model wrote.
    public var heard: String
    /// Each word of `heard` with its time in the audio, in order; empty when nothing was heard.
    public var words: [DictationWord]
    public var engine: SpeechEngineKind
    /// Speech model time, from samples to its text.
    public var transcribeSeconds: Double
    /// Hex's pipeline time, the cleanup tagger included.
    public var cleanupSeconds: Double
    /// Whether the cleanup tagger ran (Clean up what I say on, English, model ready).
    public var taggerRan: Bool

    public init(
        text: String, heard: String, words: [DictationWord] = [], engine: SpeechEngineKind,
        transcribeSeconds: Double, cleanupSeconds: Double, taggerRan: Bool
    ) {
        self.text = text
        self.heard = heard
        self.words = words
        self.engine = engine
        self.transcribeSeconds = transcribeSeconds
        self.cleanupSeconds = cleanupSeconds
        self.taggerRan = taggerRan
    }
}

/// Where one downloaded model stands.
public enum ModelState: Sendable, Equatable {
    /// Not on this device, and not downloading: `waitingFor` says why (Wi-Fi, space).
    case notDownloaded(waitingFor: DownloadWait?)
    case downloading(receivedBytes: Int64, totalBytes: Int64)
    /// On this device, not loaded (before the first prepare, after `unload` or a memory
    /// warning): the next prepare or dictate loads it.
    case downloaded
    /// Downloaded; loading, or compiling for this device on its first load.
    case preparing
    case ready
    /// Didn't download or load; trying again can help (`prepare` again).
    case failed(String)
    /// This device can't run it (no Neural Engine, an iPhone under 6 GB): dictation uses Apple
    /// Speech, and trying again won't help.
    case unavailable(String)
}

public enum DownloadWait: String, Sendable, Equatable {
    /// Hex downloads models on Wi-Fi only until mobile data is allowed (`HexModels.allowsCellular`).
    case wifi
    /// Too little free space.
    case space
}

/// What Settings shows: the engine dictation uses now, and each model's state.
public struct HexStatus: Sendable, Equatable {
    /// The engine the next dictation uses.
    public var engine: SpeechEngineKind
    /// Parakeet's download and load.
    public var speechModel: ModelState
    /// The cleanup tagger's download and load.
    public var cleanupModel: ModelState

    public init(engine: SpeechEngineKind, speechModel: ModelState, cleanupModel: ModelState) {
        self.engine = engine
        self.speechModel = speechModel
        self.cleanupModel = cleanupModel
    }
}

/// Where the package keeps downloaded models, and the network rule they download under.
public enum HexModels {
    private static let state = Mutex(Settings())

    private struct Settings {
        var directory = URL.applicationSupportDirectory.appending(path: "HexDictation/Models", directoryHint: .isDirectory)
        var allowsCellular = false
    }

    /// Apps may point this elsewhere before the first `HexDictation.prepare()`.
    public static var directory: URL {
        get { state.withLock { $0.directory } }
        set { state.withLock { $0.directory = newValue } }
    }

    /// Hex's rule: models download on Wi-Fi (or wired) only, unless this is on.
    public static var allowsCellular: Bool {
        get { state.withLock { $0.allowsCellular } }
        set { state.withLock { $0.allowsCellular = newValue } }
    }

    /// Deletes Core ML's compiled copies of the models when the app's container has moved since they were made.
    /// iOS moves it at every install. Core ML files each copy under the model's full path, so it compiles the
    /// models again for the new one and never removes the old copy: 0.6 GB per install on an iPhone Duo,
    /// 1.3 GB in the simulator. Call at launch, before anything loads a model.
    public static func dropCopiesOfAMovedContainer(
        caches: URL = .cachesDirectory, container: String = NSHomeDirectory(), defaults: UserDefaults = .standard
    ) {
        let key = "hexdictation.compiledForContainer"
        guard defaults.string(forKey: key) != container else { return }
        // Core ML's folder, inside the caches folder named for the app.
        let folders = (try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            try? FileManager.default.removeItem(at: folder.appending(path: "com.apple.e5rt.e5bundlecache"))
        }
        defaults.set(container, forKey: key)
    }
}
