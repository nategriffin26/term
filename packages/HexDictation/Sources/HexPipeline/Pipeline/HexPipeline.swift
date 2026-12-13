// Ported from Hex ios/HEXShared/DictationPipeline.swift, with the cleanup tagger call from HEXMobile/DictationController.swift.
import Foundation

/// The steps between the speech model and the text Hex inserts, the same wherever Hex
/// dictates, so a style and Lowercase apply on every path.
///
/// In order: custom vocabulary, deterministic spoken symbols, counts, and Numbers as digits,
/// Clean up what I say (`SpokenCleanupRules` for Spanish/German/Norwegian, and the cleanup
/// tagger, `CleanupTagger`, for English), the style (`TranscriptFormatter`, with Format lists'
/// `SpokenLists` and Spoken punctuation's `SpokenPunctuation` inside it), the spellings again,
/// Lowercase, then French spacing (`FrenchSpacing`, in every style but Verbatim). Every step but
/// the tagger is deterministic string processing.
///
/// Hex's Hinglish and Greeklish, Word replacements, learned fixes, Apple Intelligence's refine
/// and translation are not part of this port.
public struct HexPipeline: Sendable {
    var style: DictationStyle
    /// The dictation language (BCP 47).
    var language: String
    /// Custom vocabulary's terms; empty while it is off.
    var vocabulary: [String] = []
    var lowercase = false
    /// Settings › Dictation › Format lists (`SpokenLists`), inside the style.
    var formatLists = false
    /// Settings › Dictation › Spoken punctuation (`SpokenPunctuation`), inside the style.
    var spokenPunctuation = false
    /// Settings › Dictation › Numbers as digits (`SpokenNumbers`), before cleanup tagging,
    /// in every style but Verbatim.
    var numbersAsDigits = false
    /// Settings › Dictation › Clean up what I say.
    var cleanupTagger = true
    /// Settings › Dictation › End with a period; off, no line ends with a full stop.
    var endsWithPeriod = true
    /// The device's region locale (`Locale.current`), whose currency decides whether
    /// engine-written pound amounts ("£30") become words ("30 pounds").
    var locale: Locale = .current

    /// A pipeline for one dictation, from the preferences snapshotted when it stopped.
    /// `language` is the language the transcript came out in (BCP 47).
    public init(preferences: DictationPreferences, language: String = "en-US") {
        self.init(
            style: preferences.style,
            language: language,
            vocabulary: preferences.recognitionHints,
            lowercase: preferences.lowercase,
            formatLists: preferences.formatLists,
            spokenPunctuation: preferences.spokenPunctuation,
            numbersAsDigits: preferences.numbersAsDigits,
            cleanupTagger: preferences.cleanUp,
            endsWithPeriod: preferences.endsWithPeriod
        )
    }

    init(
        style: DictationStyle,
        language: String,
        vocabulary: [String] = [],
        lowercase: Bool = false,
        formatLists: Bool = false,
        spokenPunctuation: Bool = false,
        numbersAsDigits: Bool = false,
        cleanupTagger: Bool = true,
        endsWithPeriod: Bool = true,
        locale: Locale = .current
    ) {
        self.style = style
        self.language = language
        self.vocabulary = vocabulary
        self.lowercase = lowercase
        self.formatLists = formatLists
        self.spokenPunctuation = spokenPunctuation
        self.numbersAsDigits = numbersAsDigits
        self.cleanupTagger = cleanupTagger
        self.endsWithPeriod = endsWithPeriod
        self.locale = locale
    }

    /// Each step's text.
    struct Stages: Equatable, Sendable {
        /// What the speech model heard.
        var heard: String
        /// After custom vocabulary.
        var spelled: String
        /// After Clean up what I say.
        var tagged: String
        /// Whether `tagged` is the cleanup tagger's (`cleanupOverride` answered).
        var taggerRan: Bool
        /// What Hex inserts.
        var formatted: String
    }

    /// Hex's `DictationPipeline.run`: vocabulary spellings, spoken symbols/counts, numbers as
    /// digits, Clean up what I say (the tagger, with `engine.cleanupFamily`), the style with lists
    /// and spoken punctuation, spellings again, lowercase.
    ///
    /// The tagger runs while Clean up what I say is on, the language is English and the style
    /// isn't Verbatim. Until its model is on the device, past its time budget, or wherever it fails,
    /// the text goes on as the deterministic steps left it, as in Hex.
    public func run(_ spoken: String, engine: SpeechEngineKind) async -> PipelineOutput {
        await run(spoken, engine: engine, tagger: .shared)
    }

    /// `tagger` is `CleanupTagger`'s engine; tests pass one that scores without a model.
    func run(_ spoken: String, engine: SpeechEngineKind, tagger: CleanupV3Engine) async -> PipelineOutput {
        let started = ContinuousClock.now
        let asr = CleanupV3Asr(engine: engine)
        let terms = CustomVocabulary.recognitionHints(vocabulary)
        let style = style
        let stages = await run(spoken) { text in
            await tagger.clean(text, asr: asr, style: style, protectedTerms: terms)
        }
        let elapsed = ContinuousClock.now - started
        return PipelineOutput(
            heard: stages.heard,
            tagged: stages.tagged,
            text: stages.formatted,
            cleanupSeconds: elapsed / .seconds(1),
            taggerRan: stages.taggerRan
        )
    }

    /// `cleanupOverride` is English Clean up what I say: nil, or an answer of nil, keeps the
    /// deterministic text.
    func run(
        _ spoken: String,
        cleanupOverride: ((String) async -> String?)? = nil
    ) async -> Stages {
        let spelled = SoundAlikeSpelling.apply(vocabulary, to: VocabularySpelling.apply(vocabulary, to: spoken), language: language)
        let protectedTerms = CustomVocabulary.recognitionHints(vocabulary)
            + vocabulary.filter { $0.contains("£") }
        let tagged: String
        var taggerRan = false
        if style == .verbatim || spelled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tagged = spelled
        } else {
            let counted = SpokenCleanupRules.spokenCounts(
                in: SpokenCleanupRules.spokenSymbols(in: spelled, language: language),
                language: language
            )
            let deterministic = numbersAsDigits
                ? SpokenNumbers.digits(
                    in: counted,
                    language: language,
                    protectedTerms: protectedTerms,
                    locale: locale
                )
                : counted
            if !cleanupTagger {
                tagged = deterministic
            } else if !SpeechLanguagePicker.isEnglish(language) {
                tagged = SpokenCleanupRules.clean(deterministic, language: language)
            } else if let cleanupOverride, let overridden = await cleanupOverride(deterministic) {
                taggerRan = true
                tagged = numbersAsDigits
                    ? SpokenNumbers.pounds(
                        in: overridden,
                        language: language,
                        protectedTerms: protectedTerms,
                        locale: locale
                    )
                    : overridden
            } else {
                tagged = deterministic
            }
        }
        return Stages(
            heard: spoken,
            spelled: spelled,
            tagged: tagged,
            taggerRan: taggerRan,
            formatted: format(tagged, language: language)
        )
    }

    /// `text` in the style, then the vocabulary's spellings again (a style can lowercase a term
    /// or capitalize a sentence start: "iPhone" -> "IPhone"), then Lowercase, with Unicode's
    /// context-aware mapping, so a word-final Σ becomes ς ("ΟΔΟΣ" -> "οδος"), where Swift's
    /// `lowercased()` always gives σ, then, in French, the spaces before `? ! ; :` and inside
    /// `« »` that the styles take out (`FrenchSpacing`; Verbatim keeps the model's).
    func format(_ text: String, language: String?) -> String {
        let styled = TranscriptFormatter.format(
            text,
            style: style,
            language: language,
            lists: formatLists,
            punctuation: spokenPunctuation,
            endsWithPeriod: endsWithPeriod
        )
        let spelled = VocabularySpelling.apply(vocabulary, to: styled)
        let cased = lowercase ? spelled.lowercased(with: nil) : spelled
        return style == .verbatim ? cased : FrenchSpacing.apply(cased, language: language)
    }
}

/// One `HexPipeline.run`: what the speech model heard, what Clean up what I say left, and the
/// text to insert.
public struct PipelineOutput: Sendable, Equatable {
    /// What the speech model wrote.
    public var heard: String
    /// After custom vocabulary, spoken symbols and counts, numbers and Clean up what I say.
    public var tagged: String
    /// What to insert.
    public var text: String
    /// The pipeline's time, the cleanup tagger included.
    public var cleanupSeconds: Double
    /// Whether the cleanup tagger's text was used.
    public var taggerRan: Bool
}
