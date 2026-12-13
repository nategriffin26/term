// Ported from Hex ios/HEXMobile/CleanupV3/CleanupV3Safety.swift, with `enforce` and its vetoes brought up to
// desktop Hex's src/dictation/cleanup/v2/safety.rs, which the iOS file had drifted from (Hex's dictation.md:
// the iOS tagger matches desktop's `GuardMode::Pure`).
import Foundation

/// Vocabulary protection shared with the schema-3 safety kernel (`src/dictation/cleanup/guard.rs`).
nonisolated struct CleanupV3ProtectedTerms: Equatable, Sendable {
    private let terms: Set<String>

    init(_ rawTerms: [String] = []) {
        var collected: Set<String> = []
        for phrase in rawTerms {
            for piece in phrase.split(whereSeparator: { $0.unicodeScalars.allSatisfy(\.properties.isWhitespace) }) {
                let normalized = Self.bare(String(piece))
                if normalized.unicodeScalars.count >= 2 {
                    collected.insert(normalized)
                }
            }
        }
        self.terms = collected
    }

    func contains(_ word: String) -> Bool {
        terms.contains(Self.bare(word))
    }

    static func bare(_ word: String) -> String {
        let lowered = word.lowercased().precomposedStringWithCanonicalMapping
        let scalars = Array(lowered.unicodeScalars)
        var start = 0
        while start < scalars.count {
            let ch = scalars[start]
            if isWordScalar(ch) || ch == "$" || ch == "#" { break }
            start += 1
        }
        var end = scalars.count
        while end > start {
            let ch = scalars[end - 1]
            if isWordScalar(ch) || ch == "%" { break }
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    fileprivate static func isNumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber:
            true
        default:
            false
        }
    }

    fileprivate static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || isNumericScalar(scalar) || scalar == "_"
    }
}

/// Permanent pure safety invariants (`src/dictation/cleanup/v2/safety.rs`). Only vetoes belong
/// here: a word the model would delete stays when its immediate context makes it the clause's
/// own words, never a filler (the quotative "like", and "I mean" right after a subordinator).
nonisolated enum CleanupV3Safety {
    private static let fullwidthPunct: Set<Unicode.Scalar> = [
        "。", "、", "，", "！", "？", "：", "；",
    ]
    private static let codeSurfaceMarks: Set<Unicode.Scalar> = [
        "@", "/", "\\", "_", "`", "-",
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "cannot", "neither", "nor", "without",
    ]
    private static let quotativeLeft: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been",
        "i'm", "he's", "she's", "it's", "we're", "they're", "you're",
        "say", "says", "said", "go", "goes", "went",
    ]
    private static let quotativeRight: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it",
        "let's", "wait", "stop", "hey", "wow", "oh", "what", "why", "how",
    ]
    private static let vocalBackchannels: Set<String> = ["uh-huh", "mm-hmm", "mm-hm", "uh-uh"]
    private static let stutterNegations: Set<String> = ["no", "not", "never"]
    /// Words before a filler-tagged "I mean" that make it a subordinate clause's subject and verb.
    private static let subordinators: Set<String> = ["when", "whenever", "what", "whatever", "if"]
    private static let likeObjects: Set<String> = [
        "the", "this", "that", "these", "those", "it", "them", "him", "her", "us", "me", "you", "my",
        "our", "your", "his", "its", "their",
    ]
    private static let indefinitePronouns: Set<String> = ["anything", "everything", "nothing", "something"]
    /// Before "do like …", these make "do" the main verb ("let's do like a quick pass").
    private static let doVerbLeads: Set<String> = [
        "to", "let's", "lets", "can", "could", "will", "would", "shall", "should", "may", "might", "must",
    ]
    private static let likeSubjects: Set<String> = ["i", "you", "we", "they", "who"]
    /// Words before "it, it" that make the repeat a stutter, not an `[object, subject]` boundary.
    private static let stutterLeads: Set<String> = [
        "and", "but", "or", "nor", "so", "yet", "if", "when", "whenever", "while", "because", "since",
        "although", "though", "unless", "until", "whereas", "whether", "where", "i", "you", "he", "she",
        "we", "they", "who", "the", "a", "an", "am", "is", "are", "was", "were",
    ]
    private static let openingPrepositions: Set<String> = ["at", "by", "for", "from", "in", "of", "on", "to", "with"]
    private static let clauseSubjects: Set<String> = [
        "i", "you", "he", "she", "we", "they", "the", "a", "an", "my", "our", "your", "his", "her", "their",
    ]
    private static let questionWords: Set<String> = ["what", "why", "how", "where", "who", "when"]
    private static let repairCues: Set<String> = ["wait", "sorry", "mean", "meant", "instead", "rather"]
    private static let sentenceTerminals: Set<Character> = [".", "?", "!", "。", "？", "！"]
    private static let terminalClosers: Set<Character> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}", "\u{00bb}",
    ]
    private static let wordOpeners: Set<Character> = [
        "\"", "'", "(", "[", "{", "\u{201c}", "\u{2018}", "\u{00ab}",
    ]

    static func surfaceLocked(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        if scalars.contains(where: CleanupV3Atoms.cjk)
            || scalars.contains(where: { fullwidthPunct.contains($0) })
            || scalars.contains(where: { codeSurfaceMarks.contains($0) })
            || word.hasPrefix("--") {
            return true
        }
        let hasNumeric = scalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
        if hasNumeric {
            let normalized = CleanupV3ITN.norm(word)
            let allAsciiDigits = normalized.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            if !allAsciiDigits {
                return true
            }
        }
        if zip(scalars, scalars.dropFirst()).contains(where: { $0.properties.isLowercase && $1.properties.isUppercase }) {
            return true
        }
        if word.contains(".") {
            let alnumParts = word.split(separator: ".", omittingEmptySubsequences: false).filter { part in
                part.unicodeScalars.contains {
                    $0.properties.isAlphabetic || CleanupV3ProtectedTerms.isNumericScalar($0)
                }
            }
            if alnumParts.count > 1 {
                return true
            }
        }
        return false
    }

    static func caseLocked(_ word: String) -> Bool {
        surfaceLocked(word) || word.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
    }

    private static func isNegation(_ bare: String) -> Bool {
        negations.contains(bare) || bare.hasSuffix("n't")
    }

    private static func isProtected(_ word: String, terms: CleanupV3ProtectedTerms) -> Bool {
        let bare = straightened(CleanupV3ITN.norm(word))
        if vocalBackchannels.contains(bare) {
            return terms.contains(word)
        }
        return terms.contains(word)
            || caseLocked(word)
            || word.unicodeScalars.contains(where: CleanupV3Atoms.cjk)
            || word.contains("-")
            || isNegation(bare)
    }

    private static func endsTerminal(_ word: String) -> Bool {
        word.reversed().first { !terminalClosers.contains($0) }.map(sentenceTerminals.contains) == true
    }

    static func startsUppercaseLetter(_ word: String) -> Bool {
        word.first { !wordOpeners.contains($0) }?.isUppercase == true
    }

    /// I6: only the right-context quotative subset, never "was like super flaky".
    private static func isQuotative(_ words: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count, CleanupV3ITN.norm(words[index]) == "like" else {
            return false
        }
        let left = straightened(CleanupV3ITN.norm(words[index - 1]))
        let right = straightened(CleanupV3ITN.norm(words[index + 1]))
        guard quotativeLeft.contains(left) else { return false }
        let nextWord = words[index + 1]
        if let first = nextWord.unicodeScalars.first, first == "\"" || first == "\u{201c}" || first == "\u{2018}" {
            return true
        }
        return quotativeRight.contains(right)
    }

    /// The start of a filler-tagged "I mean" that is the subject and verb of a
    /// subordinate clause ("when I mean best flight", "what I mean is"), never a
    /// discourse filler. Any punctuation after the subordinator ("when, I mean,")
    /// leaves it a filler.
    private static func isSubordinateIMean(_ words: [String], _ actions: [CleanupV3Action], at i: Int) -> Bool {
        i > 0
            && i + 1 < words.count
            && actions[i] == .deleteFiller
            && actions[i + 1] == .deleteFiller
            && CleanupV3ITN.norm(words[i]) == "i"
            && CleanupV3ITN.norm(words[i + 1]) == "mean"
            && endsAlphanumeric(words[i - 1])
            && subordinators.contains(CleanupV3ITN.norm(words[i - 1]))
    }

    /// Emphatic auxiliary or transitive verb "like" ("I do like the...",
    /// "I kind of do like being...", "you actually like it"), never filler "like".
    private static func isGrammaticalVerbLike(_ words: [String], at i: Int) -> Bool {
        guard i > 0, i + 1 < words.count, CleanupV3ITN.norm(words[i]) == "like",
              endsAlphanumeric(words[i - 1], orApostrophe: true) else {
            return false
        }
        let left = straightened(CleanupV3ITN.norm(words[i - 1]))
        let right = straightened(CleanupV3ITN.norm(words[i + 1]))
        let isGerund = right.utf8.count >= 5 && right.hasSuffix("ing") && !indefinitePronouns.contains(right)
        let isDefiniteObjectOrGerund = isGerund || likeObjects.contains(right)
        let isAnyNounPhraseOrGerund = isDefiniteObjectOrGerund || right == "a" || right == "an"
        let beforeLeft: String? = i >= 2 && endsAlphanumeric(words[i - 2], orApostrophe: true)
            ? straightened(CleanupV3ITN.norm(words[i - 2]))
            : nil
        switch left {
        case "don't", "doesn't", "didn't":
            return isAnyNounPhraseOrGerund
        case "do", "does", "did":
            return isDefiniteObjectOrGerund && beforeLeft.map { !doVerbLeads.contains($0) } == true
        case "actually", "really":
            return isAnyNounPhraseOrGerund && beforeLeft.map(likeSubjects.contains) == true
        default:
            return false
        }
    }

    private static func isIdiomaticLaLa(_ words: [String], at i: Int) -> Bool {
        CleanupV3ITN.norm(words[i]) == "la"
            && (i + 1 < words.count && CleanupV3ITN.norm(words[i + 1]) == "la"
                || i > 0 && CleanupV3ITN.norm(words[i - 1]) == "la")
    }

    /// Comma-separated `[object, subject]` pronoun boundary ("Archive all that, that sounds good",
    /// "drop it, it works"), never a subject or complementizer stutter.
    private static func isClauseBoundaryRepeat(_ words: [String], start: Int, end: Int) -> Bool {
        guard end - start == 1, start > 0, end + 1 < words.count else { return false }
        let word = words[start]
        guard word.hasSuffix(",") else { return false }
        let bare = CleanupV3ITN.norm(word)
        guard bare == "it" || bare == "that" || bare == "this", CleanupV3ITN.norm(words[end]) == bare else {
            return false
        }
        let previousRaw = words[start - 1]
        guard endsAlphanumeric(previousRaw) else { return false }
        let previous = CleanupV3ITN.norm(previousRaw)
        if stutterLeads.contains(previous) || start == 1 && openingPrepositions.contains(previous) {
            return false
        }
        return !clauseSubjects.contains(straightened(CleanupV3ITN.norm(words[end + 1])))
    }

    private static func isClauseFinalActually(
        _ words: [String], _ actions: [CleanupV3Action], start: Int, end: Int
    ) -> Bool {
        guard end - start >= 2,
              (start..<end).contains(where: { actions[$0] == .deleteCorrection }),
              CleanupV3ITN.norm(words[end - 1]) == "actually" else {
            return false
        }
        let last = words[end - 1]
        let mark = last.reversed().first { !terminalClosers.contains($0) || $0 == "\u{00bb}" }
        return end == words.count || endsTerminal(last) || mark == ";" || mark == ":"
    }

    private static func pairedReplacementAllows(
        _ words: [String], start: Int, end: Int, at i: Int, terms: CleanupV3ProtectedTerms
    ) -> Bool {
        guard end < words.count else { return false }
        let word = words[i]
        let bare = straightened(CleanupV3ITN.norm(word))
        let right = words[end]
        let rightBare = straightened(CleanupV3ITN.norm(right))
        if isNegation(bare) {
            let cueNo = bare == "no"
                && !questionWords.contains(rightBare)
                && (start..<end).contains { repairCues.contains(CleanupV3ITN.norm(words[$0])) }
            if !cueNo && !isNegation(rightBare) {
                return false
            }
        }
        if hasNumber(word) && !hasNumber(right) && CleanupV3ITN.number([right]) == nil {
            return false
        }
        if word.unicodeScalars.contains(where: CleanupV3Atoms.cjk)
            && !right.unicodeScalars.contains(where: CleanupV3Atoms.cjk) {
            return false
        }
        let bothCapitalized = startsUppercaseLetter(word) && startsUppercaseLetter(right)
        if (surfaceLocked(word) || word.contains("-"))
            && !surfaceLocked(right) && !right.contains("-") && !bothCapitalized {
            return false
        }
        if terms.contains(word) && !terms.contains(right) && !surfaceLocked(right) && !bothCapitalized {
            return false
        }
        return true
    }

    /// Marks tokens in `start..<end` covered by a stacked or suffix lexical repeat
    /// of `words[end...]` (allowing model-tagged filler bridges, e.g.
    /// "can't we [uh] can't we" and "[I,] [I don't,] I don't").
    private static func repeatedMask(
        _ words: [String], _ actions: [CleanupV3Action], start: Int, end: Int
    ) -> [Bool] {
        let length = end - start
        var validTail = [Bool](repeating: false, count: length + 1)
        var stepEnd = [(next: Int, isRepeat: Bool)?](repeating: nil, count: length)
        validTail[length] = true
        for offset in stride(from: length - 1, through: 0, by: -1) {
            let index = start + offset
            if actions[index] == .deleteFiller && validTail[offset + 1] {
                validTail[offset] = true
                stepEnd[offset] = (offset + 1, false)
                continue
            }
            for nextOffset in stride(from: length, through: offset + 1, by: -1) where validTail[nextOffset] {
                let n = nextOffset - offset
                if end + n <= words.count,
                   actions[end..<(end + n)].allSatisfy({ !$0.isDelete }),
                   sameWords(words[index..<(start + nextOffset)], words[end..<(end + n)]),
                   !(n == 1 && stutterNegations.contains(CleanupV3ITN.norm(words[index]))) {
                    validTail[offset] = true
                    stepEnd[offset] = (nextOffset, true)
                    break
                }
            }
        }
        var mask = [Bool](repeating: false, count: length)
        if var current = (0..<length).first(where: { validTail[$0] }) {
            while current < length, let step = stepEnd[current] {
                if step.isRepeat {
                    for offset in current..<step.next {
                        mask[offset] = true
                    }
                }
                current = step.next
            }
        }
        return mask
    }

    /// Revert a whole proposed gap if any protected atom would be lost.
    /// `paired` is true only for a structurally valid reparandum+cue run, never
    /// merely because the independent v2 head named DELETE_CORRECTION.
    @discardableResult
    static func enforce(
        words: [String],
        actions: inout [CleanupV3Action],
        paired: [Bool],
        terms: CleanupV3ProtectedTerms
    ) -> Int {
        var restored = 0
        var start = 0
        while start < actions.count {
            guard actions[start].isDelete else {
                start += 1
                continue
            }
            // Evaluate leading fillers/openers separately from an adjacent restart
            // or correction so a protected token in one never vetoes the other.
            let kind = actions[start]
            var end = start + 1
            if kind == .deleteFiller || kind == .deleteOpener {
                while end < actions.count && actions[end] == kind {
                    end += 1
                }
            } else {
                while end < actions.count && actions[end].isDelete {
                    end += 1
                }
            }
            // A deletion that crosses a sentence end keeps the completed sentence before it,
            // unless the deleted words repeat right after ("check this? check this").
            if let previousKept = (0..<start).last(where: { !actions[$0].isDelete }),
               !endsTerminal(words[previousKept]),
               let terminal = (start..<end).first(where: { endsTerminal(words[$0]) }),
               !(start...terminal).allSatisfy({ actions[$0] == .deleteFiller }) {
                let n = terminal + 1 - start
                let exactRepeat = end + n <= words.count
                    && actions[end..<(end + n)].allSatisfy { !$0.isDelete }
                    && sameWords(words[start...terminal], words[end..<(end + n)])
                    && !(n == 1
                        && (stutterNegations.contains(CleanupV3ITN.norm(words[start])) || !endsTerminal(words[end])))
                if !exactRepeat {
                    for index in start...terminal {
                        actions[index] = .keep
                    }
                    restored += n
                    start = terminal + 1
                    continue
                }
            }
            let spanPaired = start == 0 || !paired[start - 1] || actions[start - 1].isDelete
            let repeated = repeatedMask(words, actions, start: start, end: end)
            let veto = isClauseFinalActually(words, actions, start: start, end: end)
                || isClauseBoundaryRepeat(words, start: start, end: end)
                || (start..<end).contains { i in
                    (isQuotative(words, at: i) || isGrammaticalVerbLike(words, at: i)) && actions[i].isDelete
                        || isIdiomaticLaLa(words, at: i)
                        || !repeated[i - start]
                        && isProtected(words[i], terms: terms)
                        && !(spanPaired && paired[i]
                            && pairedReplacementAllows(words, start: start, end: end, at: i, terms: terms))
                }
            if veto {
                for index in start..<end {
                    actions[index] = .keep
                }
                restored += end - start
            } else {
                // Only the two words return; other fillers in the run still go.
                for i in start..<end where isSubordinateIMean(words, actions, at: i) {
                    actions[i] = .keep
                    actions[i + 1] = .keep
                    restored += 2
                }
            }
            start = end
        }

        if !actions.isEmpty && actions.allSatisfy(\.isDelete) {
            restored += actions.count
            for index in actions.indices {
                actions[index] = .keep
            }
        }
        return restored
    }

    private static func sameWords(_ left: ArraySlice<String>, _ right: ArraySlice<String>) -> Bool {
        zip(left, right).allSatisfy { left, right in
            let normalized = CleanupV3ITN.norm(left)
            return !normalized.isEmpty && normalized == CleanupV3ITN.norm(right)
        }
    }

    private static func hasNumber(_ word: String) -> Bool {
        word.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
    }

    private static func endsAlphanumeric(_ word: String, orApostrophe: Bool = false) -> Bool {
        guard let last = word.unicodeScalars.last else { return false }
        return last.properties.isAlphabetic
            || CleanupV3ProtectedTerms.isNumericScalar(last)
            || orApostrophe && (last == "'" || last == "\u{2019}")
    }

    private static func straightened(_ word: String) -> String {
        word.replacingOccurrences(of: "\u{2019}", with: "'")
    }
}