// Ported from Hex ios/HEXMobile/CleanupV3/CleanupV3Render.swift, with desktop Hex's sentence-start and
// dangling-terminal guards from src/dictation/cleanup/v2/v3/render.rs and english_casing.rs, which the iOS
// renderer lacked (Term's bench: "Okay, so in …" came back "Okay, So In …").
import Foundation

/// Schema-3 structural decoder and delta-only renderer (`src/dictation/cleanup/v2/v3.rs` + `v3/render.rs`).
nonisolated enum CleanupV3Decoder {
    private static let closingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}",
    ]
    private static let trailingClauseMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":", "\u{2014}", "\u{2013}",
    ]
    private static let rawPunctMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let terminalMarks: Set<Unicode.Scalar> = [
        ".", "?", "!",
    ]
    /// Quotes and brackets that may open a word (`english_casing.rs` `LEAD_OPENERS_BEFORE_ABBREV`).
    private static let wordOpeners: Set<Character> = [
        "(", "[", "{", "\"", "'", "\u{201c}", "\u{2018}", "\u{00ab}",
    ]
    /// `english_casing.rs` `PROSE_SENTENCE_CLOSERS`.
    private static let proseSentenceClosers: Set<Character> = [
        ",", "?", "!", ";", ":", "\"", "\u{201d}", ")", "]",
    ]
    /// Closers after a sentence's last mark ("done." or "(done.)").
    private static let sentenceEndClosers: Set<Character> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}", "\u{00bb}",
    ]
    /// Commands written in lowercase even at a sentence start (`english_casing.rs` `CLI_ONLY_COMMANDS`).
    private static let cliOnlyCommands: Set<Substring> = [
        "bunx", "chmod", "chown", "journalctl", "kubectl", "mkdir", "npm", "npx", "pnpm", "podman",
        "pytest", "rustc", "rustup", "sudo", "systemctl",
    ]
    /// `git` and `cargo` subcommands that make a sentence-start `git`/`cargo` a command
    /// (`english_casing.rs` `CLI_SUBCOMMANDS`).
    private static let cliSubcommands: Set<Substring> = [
        "branch", "build", "check", "checkout", "clippy", "clone", "commit", "diff", "fetch", "fmt",
        "install", "log", "merge", "nextest", "pull", "push", "rebase", "run", "stash", "status",
        "test",
    ]
    private static let questionWords: Set<String> = [
        "what", "which", "who", "whom", "where", "whatever", "whichever",
    ]
    private static let prepositions: Set<String> = [
        "about", "against", "among", "at", "between", "by", "despite", "during", "for", "from", "in",
        "into", "of", "on", "onto", "through", "to", "toward", "towards", "under", "upon", "via", "with",
        "within", "without",
    ]
    private static let auxiliaries: Set<String> = [
        "am", "is", "are", "was", "were", "be", "isn't", "aren't", "wasn't", "weren't", "do", "does",
        "did", "don't", "doesn't", "didn't", "have", "has", "had", "haven't", "hasn't", "hadn't", "can",
        "can't", "cannot", "could", "couldn't", "should", "shouldn't", "would", "wouldn't", "will",
        "won't", "shall", "may", "might", "must",
    ]

    static func decode(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        protectedTerms: CleanupV3ProtectedTerms
    ) throws -> (rendered: String, states: [Int], restored: Int) {
        guard atoms.items.count == logits.count else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 atom count mismatch")
        }
        let settings = config.decode(for: asr)
        var emissions = logits.map(\.action)
        if !settings.deleteOpeners {
            for index in emissions.indices {
                emissions[index][1] = -.infinity
                emissions[index][2] = -.infinity
            }
        }
        var states = CleanupV3CRF.actionCRF(config.actionCRF, keepBias: settings.keepBias)
            .gated(emissions, floor: settings.minSpanProb)
        let spans = CleanupV3CRF.spanCRF().viterbi(logits.map(\.span))
        var actions = states.map(CleanupV3Action.fromState)
        let paired = states.map { $0 >= 11 }
        let words = atoms.items.map(\.core)
        let restored = CleanupV3Safety.enforce(
            words: words,
            actions: &actions,
            paired: paired,
            terms: protectedTerms
        )
        for index in states.indices where !actions[index].isDelete {
            states[index] = 0
        }
        let rendered = render(
            atoms: atoms,
            logits: logits,
            actions: actions,
            spans: spans,
            pair: config.punctPair,
            decode: settings,
            asr: asr
        )
        return (rendered, states, restored)
    }

    private static func winner(_ logits: [Float], floor: Double) -> Int {
        var peak: Float = -.infinity
        for value in logits where value > peak {
            peak = value
        }
        guard peak.isFinite else { return 0 }
        let best = logits.firstIndex(of: peak) ?? 0
        var total = 0.0
        for value in logits {
            total += exp(Double(value - peak))
        }
        return (1.0 / total) >= floor ? best : 0
    }

    static func casing(_ raw: String, edit: Int) -> String {
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first else { return "" }
        switch edit {
        case 1:
            var out = String(first).uppercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 2:
            var out = String(first).lowercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 3:
            return raw.uppercased()
        default:
            return raw
        }
    }

    static func punctuation(core: String, sep: String, edit: Int, next: String?) -> (String, String) {
        if edit == 0 || (next == nil && (edit == 7 || edit == 8)) {
            return (core, sep)
        }
        let scalars = Array(core.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        var bareEnd = end
        while bareEnd > 0 && trailingClauseMarks.contains(scalars[bareEnd - 1]) {
            bareEnd -= 1
        }
        let bare = string(scalars[0..<bareEnd])
        let suffix = string(scalars[end..<scalars.count])
        let mark: String = switch edit {
        case 2: ","
        case 3: "."
        case 4: "?"
        case 5: "!"
        case 6: ":"
        default: ""
        }
        let out = "\(bare)\(mark)\(suffix)"

        var gapScalars = String.UnicodeScalarView()
        for ch in sep.unicodeScalars where ch != "\u{2014}" && ch != "\u{2013}" && ch != "-" {
            gapScalars.append(ch)
        }
        var gap = String(gapScalars)
        switch edit {
        case 7:
            gap = "\n"
        case 8:
            gap = "\n- "
        default:
            if gap.isEmpty,
               !sep.isEmpty,
               let right = next {
                let rightFirstCJK = right.unicodeScalars.first.map(CleanupV3Atoms.cjk) ?? false
                let bareLastCJK = bare.unicodeScalars.last.map(CleanupV3Atoms.cjk) ?? false
                if !rightFirstCJK && !bareLastCJK {
                    gap.append(" ")
                }
            }
        }
        return (out, gap)
    }

    static func render(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        actions: [CleanupV3Action],
        spans: [Int],
        pair: CleanupV3PairReadout,
        decode: CleanupV3Decode,
        asr: CleanupV3Asr
    ) -> String {
        let kept = actions.enumerated().compactMap { index, action in
            action.isDelete ? nil : index
        }
        var out = atoms.leading
        let spanKinds: [CleanupV3SpanKind] = [.number, .email, .url, .code, .unit]
        // Desktop's sentence state: CAP_FIRST only where a sentence starts, and a terminal mark
        // never after a dangling article or preposition.
        var prevEndedSentence = true
        var prevEndedProseSentence = true
        var clauseHasWh = false
        var prevSurvivorEnd: Int?

        var m = 0
        while m < kept.count {
            let start = kept[m]
            var i = start
            var core = atoms.items[i].core
            var consumed = 1

            // Closed grammar ITN consumes only an intact BIO run of surviving atoms.
            if decode.useItn && spans[i] % 2 == 1 {
                var end = i + 1
                while end < actions.count && spans[end] == spans[i] + 1 {
                    end += 1
                }
                let kind = spanKinds[(spans[i] - 1) / 2]
                let spanWords = atoms.items[i..<end].map(\.core)
                let prevWord = prevSurvivorEnd.map { atoms.items[$0].core }
                let nextAfterSpan = m + (end - i) < kept.count ? atoms.items[kept[m + (end - i)]].core : nil
                if actions[i..<end].allSatisfy({ !$0.isDelete }),
                   let formatted = CleanupV3ITN.formatWithContext(
                       kind, tokens: spanWords, prev: prevWord, next: nextAfterSpan
                   ) {
                    core = formatted
                    consumed = end - i
                    i = end - 1
                }
            }

            if atoms.items[start...i].contains(where: { questionWords.contains(CleanupV3ITN.norm($0.core)) }) {
                clauseHasWh = true
            }

            let atom = atoms.items[i]
            let next = (m + consumed < kept.count) ? kept[m + consumed] : nil
            let nextCore = next.map { atoms.items[$0].core }
            let right = next ?? actions.count
            let seam = right > i + 1

            var features = [Float](repeating: 0, count: 131)
            for k in 0..<64 {
                features[k] = logits[i].left[k]
            }
            if let j = next {
                for k in 0..<64 {
                    features[64 + k] = logits[j].right[k]
                }
            }
            features[128] = seam ? 1 : 0
            let hasCommaOrDash = atom.core.hasSuffix(",")
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")
            features[129] = hasCommaOrDash ? 1 : 0
            let hadDeletedTerminal = ((i + 1) < right) && atoms.items[(i + 1)..<right].contains { deleted in
                endsWithScalar(in: terminalMarks, strippingClosingWrappersFrom: deleted.core)
            }
            features[130] = hadDeletedTerminal ? 1 : 0

            var scores = [Float](repeating: 0, count: 9)
            for row in 0..<9 {
                var sum = pair.bias[row]
                let weights = pair.weight[row]
                for col in 0..<131 {
                    sum += weights[col] * features[col]
                }
                scores[row] = sum
            }

            let rawPunct = endsWithScalar(in: rawPunctMarks, strippingClosingWrappersFrom: atom.core)
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")

            for edit in 1..<9 {
                let allowed: Bool
                if asr.punctuated {
                    allowed = (seam || rawPunct) && (1...4).contains(edit)
                } else {
                    allowed = seam || (!rawPunct && (2...4).contains(edit))
                }
                if !allowed || (next == nil && (edit == 7 || edit == 8)) {
                    scores[edit] = -.infinity
                }
            }

            let surfaceLocked = CleanupV3Safety.surfaceLocked(core)
                || atoms.items[start...i].contains { CleanupV3Safety.surfaceLocked($0.core) }
            let punctFloor = (asr.punctuated && !seam)
                ? Double(decode.minNonseamPunctEditProb)
                : decode.minPunctEditProb
            var punctEdit = surfaceLocked ? 0 : winner(scores, floor: punctFloor)
            if !seam, !rawPunct, punctEdit == 3 || punctEdit == 4, let nextCore,
               danglingNonseamTerminal(
                   left: atom.core, atSentenceStart: prevEndedSentence, right: nextCore, clauseHasWh: clauseHasWh
               ) {
                punctEdit = 0
            }

            let caseLocked = CleanupV3Safety.caseLocked(core)
                || atoms.items[start...i].contains { CleanupV3Safety.caseLocked($0.core) }
            var caseEdit = 0
            if !caseLocked {
                caseEdit = winner(logits[start].casing, floor: decode.minCaseEditProb)
                let preservesLower = preservesLowercaseSentenceStart(core, next: nextCore)
                if (!prevEndedSentence || preservesLower) && caseEdit == 1 {
                    caseEdit = 0
                }
                // A deleted capitalized opener ("Um, so …", "Sorry, make …") hands its capital on.
                let deletedFrom = prevSurvivorEnd.map { $0 + 1 } ?? 0
                if prevEndedProseSentence, deletedFrom < start, caseEdit != 3, !preservesLower,
                   atoms.items[deletedFrom..<start].contains(where: { CleanupV3Safety.startsUppercaseLetter($0.core) }) {
                    caseEdit = 1
                }
            }

            let casedCore = casing(core, edit: caseEdit)
            let trailing = (next == nil && seam)
                ? (atoms.items.last?.trailingSep ?? atom.trailingSep)
                : atom.trailingSep
            let (finalCore, sep) = punctuation(
                core: casedCore,
                sep: trailing,
                edit: punctEdit,
                next: nextCore
            )
            let stem = trimmingEnd(Substring(finalCore), sentenceEndClosers)
            prevEndedProseSentence = sep.contains("\n") || stem.last.map { ".?!。？！".contains($0) } == true
            prevEndedSentence = prevEndedProseSentence || stem.last.map { ":：".contains($0) } == true
            if prevEndedSentence {
                clauseHasWh = false
            }
            prevSurvivorEnd = i
            out.append(finalCore)
            out.append(sep)
            m += consumed
        }

        return decode.useItn ? CleanupV3Clock.formatText(out) : out
    }

    /// Desktop's `dangling_nonseam_terminal`: a "." or "?" the model put between words would
    /// leave an article ("the", "a") or a preposition before an auxiliary ("ready for. did you")
    /// hanging.
    private static func danglingNonseamTerminal(
        left raw: String,
        atSentenceStart: Bool,
        right rightRaw: String,
        clauseHasWh: Bool
    ) -> Bool {
        let left = CleanupV3ITN.norm(raw)
        if left == "the" || left == "an" || raw == "a" || (atSentenceStart && raw == "A") {
            return true
        }
        if clauseHasWh {
            return false
        }
        let right = CleanupV3ITN.norm(rightRaw).replacingOccurrences(of: "\u{2019}", with: "'")
        return prepositions.contains(left) && auxiliaries.contains(right)
    }

    /// Desktop's `english_casing::preserves_lowercase_sentence_start`: "etc", "vs", commands
    /// written in lowercase ("npm", "sudo"), and `git`/`cargo` before a flag or subcommand keep
    /// their lowercase even where a sentence starts.
    static func preservesLowercaseSentenceStart(_ word: String, next: String?) -> Bool {
        let core = sentenceCore(trimmingEnd(word.drop { wordOpeners.contains($0) }, proseSentenceClosers))
        if core == "etc" || core == "vs" || cliOnlyCommands.contains(core) {
            return true
        }
        if core == "git" || core == "cargo", let next {
            let argument = trimmingEnd(trimmingEnd(Substring(next), proseSentenceClosers), ["."])
            if argument.hasPrefix("-") || cliSubcommands.contains(argument) {
                return true
            }
        }
        return false
    }

    /// A word without its one final full stop, unless the word has another ("e.g.").
    private static func sentenceCore(_ text: Substring) -> Substring {
        guard text.hasSuffix(".") else { return text }
        let stem = text.dropLast()
        return stem.contains(".") ? text : stem
    }

    private static func trimmingEnd(_ text: Substring, _ characters: Set<Character>) -> Substring {
        var end = text.endIndex
        while end > text.startIndex, characters.contains(text[text.index(before: end)]) {
            end = text.index(before: end)
        }
        return text[..<end]
    }

    private static func endsWithScalar(
        in set: Set<Unicode.Scalar>,
        strippingClosingWrappersFrom text: String
    ) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return false }
        return set.contains(scalars[end - 1])
    }

    private static func string(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: slice)
        return String(view)
    }
}