// Ported from Hex ios/HEXShared/CustomVocabularySettings.swift (its limits and `sanitize`) and DictationCorrections.swift (`recognitionHints`, without learned fixes).
import Foundation

/// Custom vocabulary's terms as Hex keeps them.
enum CustomVocabulary {
    static let maxTermCount = 100
    static let maxTermLength = 64

    /// Trims each term, drops blanks, terms whose letters and digits are shorter
    /// than two characters, duplicates of the same spelling key, terms longer than
    /// 64 characters, and anything past Apple's 100 contextual-string limit.
    static func sanitize(_ rawTerms: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        for rawTerm in rawTerms {
            let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maxTermLength else { continue }

            let key = VocabularySpelling.normalizedKey(term)
            guard key.count >= 2, seen.insert(key).inserted else { continue }

            result.append(term)
            if result.count == maxTermCount {
                break
            }
        }

        return result
    }

    /// The custom vocabulary terms without duplicates and within Apple's contextual-string limit.
    static func recognitionHints(_ vocabulary: [String]) -> [String] {
        var seen = Set<String>()
        var hints: [String] = []
        for term in vocabulary {
            let key = VocabularySpelling.normalizedKey(term)
            guard key.count >= 2, seen.insert(key).inserted else { continue }
            hints.append(term)
            if hints.count == maxTermCount { break }
        }
        return hints
    }
}

extension DictationPreferences {
    /// Custom vocabulary as Hex keeps it (`CustomVocabulary.sanitize`): the terms the pipeline
    /// spells and protects, and Apple Speech's recognition hints (its contextual strings).
    public var recognitionHints: [String] {
        CustomVocabulary.sanitize(vocabulary)
    }
}
