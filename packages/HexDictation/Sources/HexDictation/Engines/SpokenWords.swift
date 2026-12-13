import Foundation

/// What a speech engine heard: its text, and each word with its time in the audio.
struct Recognition: Sendable, Equatable {
    var text: String
    var words: [DictationWord] = []
}

/// Turns an engine's timed pieces of text into words.
enum SpokenWords {
    /// A stretch of the engine's text and when it was spoken, in seconds from the first sample.
    /// Parakeet's are SentencePiece pieces ("▁wor", "ld", "."), Apple Speech's are attributed runs
    /// ("world. "). Whitespace (or SentencePiece's "▁") is the only word boundary.
    struct Piece: Equatable {
        var text: String
        var start: Double
        var end: Double
    }

    /// Sentence punctuation that belongs to the word before it even when a piece starts with a boundary marker.
    private static let trailingPunctuation: Set<Character> = [".", ",", "?", "!", ";", ":", "…"]

    /// A piece's text is spread over its time by character, so a piece that holds several words
    /// still gives each its own time, and a word of one piece gets exactly the piece's time.
    static func merge(_ pieces: [Piece]) -> [DictationWord] {
        var words: [DictationWord] = []
        var current = ""
        var start = 0.0
        var end = 0.0

        func flush() {
            if !current.isEmpty { words.append(DictationWord(text: current, start: start, end: end)) }
            current = ""
        }

        for piece in pieces {
            let characters = Array(piece.text.replacingOccurrences(of: "\u{2581}", with: " "))
            guard let first = characters.firstIndex(where: { !$0.isWhitespace }),
                  let last = characters.lastIndex(where: { !$0.isWhitespace }) else {
                // Spaces alone only end the word before them.
                if !characters.isEmpty { flush() }
                continue
            }
            let core = characters[first...last]
            let attachesToPreviousWord = !current.isEmpty && core.allSatisfy(trailingPunctuation.contains)
            if first > 0, !attachesToPreviousWord { flush() }
            let duration = piece.end - piece.start
            for (offset, character) in core.enumerated() {
                if character.isWhitespace {
                    flush()
                    continue
                }
                if current.isEmpty { start = piece.start + duration * Double(offset) / Double(core.count) }
                current.append(character)
                end = piece.start + duration * Double(offset + 1) / Double(core.count)
            }
            if last < characters.count - 1 { flush() }
        }
        flush()
        return words
    }
}
