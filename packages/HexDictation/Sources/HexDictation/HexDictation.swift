@_exported import HexPipeline

/// Hex's on-device dictation: samples to the text Hex would insert. The only API apps call;
/// on iOS, `DictationAudioSession` sets up the recorder's audio session around a capture.
public enum HexDictation {
    /// Gets the engine ready in the background: Parakeet's download (HexModels rule, 2 GB free)
    /// and load/compile, Apple Speech's assets for en-US, and the cleanup tagger. Idempotent.
    /// `.appleSpeech` releases Parakeet: every dictation then uses Apple Speech until another
    /// prepare picks Parakeet. Takes effect before the next `dictate`.
    public static func prepare(engine: SpeechEngineKind = .parakeetV2) {
        Dictation.shared.request(engine)
    }

    /// 16 kHz mono Float32 samples to the text Hex would insert. Under 0.30 s, or no words:
    /// empty text, no error. Uses Parakeet when it is loaded, Apple Speech otherwise, as Hex's
    /// keyboard does: it never waits for Parakeet's load, and while one dictation runs on
    /// Parakeet another goes to Apple Speech. Throws only when Apple Speech can't transcribe
    /// (its assets won't install); its errors say why in a sentence.
    public static func dictate(_ samples: [Float], preferences: DictationPreferences) async throws -> DictationResult {
        try await Dictation.shared.dictate(samples, preferences: preferences)
    }

    public static func status() async -> HexStatus {
        await Dictation.shared.status()
    }

    /// The current status, then each change.
    public static func statusUpdates() -> AsyncStream<HexStatus> {
        Dictation.shared.statusUpdates()
    }

    /// Frees the speech model and the tagger; the next prepare or dictate loads them again.
    public static func unload() async {
        await Dictation.shared.unload()
    }
}
