// Ported from Hex ios/HEXMobile/CleanupV3/CleanupV3ITN.swift, with desktop Hex's context-aware number,
// time and code grammars from src/dictation/cleanup/v2/itn.rs, itn/time.rs and itn/code.rs, which the
// iOS file had drifted from ("ten thirteen" became "10:13" and "plus button" became "+button").
import Foundation

/// Span categories emitted by Cleanup Tagger v3's BIO span head (`src/dictation/cleanup/v2/itn.rs`).
nonisolated enum CleanupV3SpanKind: CaseIterable, Equatable, Sendable {
    case number
    case unit
    case email
    case url
    case code
}

/// Deterministic inverse text normalization (ITN) grammars (`src/dictation/cleanup/v2/itn.rs`).
///
/// Only intact surviving spans tagged by the model are formatted; unrecognized spans return `nil`
/// so the caller keeps the words as heard.
nonisolated enum CleanupV3ITN {
    private static let onesTable: [String: UInt64] = [
        "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]

    private static let tensTable: [String: UInt64] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let scalesTable: [String: UInt64] = [
        "thousand": 1_000,
        "million": 1_000_000,
        "billion": 1_000_000_000,
    ]

    private static let ordinalsTable: [String: (value: UInt64, suffix: String)] = [
        "first": (1, "st"), "second": (2, "nd"), "third": (3, "rd"), "fourth": (4, "th"),
        "fifth": (5, "th"), "sixth": (6, "th"), "seventh": (7, "th"), "eighth": (8, "th"),
        "ninth": (9, "th"), "tenth": (10, "th"), "eleventh": (11, "th"), "twelfth": (12, "th"),
        "thirteenth": (13, "th"), "fourteenth": (14, "th"), "fifteenth": (15, "th"),
        "sixteenth": (16, "th"), "seventeenth": (17, "th"), "eighteenth": (18, "th"),
        "nineteenth": (19, "th"), "twentieth": (20, "th"), "thirtieth": (30, "th"),
        "fortieth": (40, "th"), "fiftieth": (50, "th"), "sixtieth": (60, "th"),
        "seventieth": (70, "th"), "eightieth": (80, "th"), "ninetieth": (90, "th"),
    ]

    private static let currenciesTable: [String: String] = [
        "dollar": "$", "dollars": "$", "buck": "$", "bucks": "$",
        "euro": "\u{20ac}", "euros": "\u{20ac}",
        "pound": "\u{a3}", "pounds": "\u{a3}",
    ]

    private static let unitsTable: [String: String] = [
        "millisecond": "millisecond", "milliseconds": "milliseconds", "ms": "ms",
        "second": "second", "seconds": "seconds", "sec": "s", "secs": "s",
        "minute": "minute", "minutes": "minutes", "min": "min", "mins": "min",
        "hour": "hour", "hours": "hours", "hr": "hr", "hrs": "hrs",
        "kilogram": "kg", "kilograms": "kg", "kilo": "kg", "kilos": "kg",
        "gram": "g", "grams": "g",
        "milligram": "milligram", "milligrams": "milligrams",
        "pound": "lb", "pounds": "lb", "ounce": "oz", "ounces": "oz",
        "kilometer": "km", "kilometers": "km", "kilometre": "km", "kilometres": "km",
        "meter": "m", "meters": "m", "metre": "m", "metres": "m",
        "centimeter": "cm", "centimeters": "cm", "millimeter": "mm", "millimeters": "mm",
        "mile": "mi", "miles": "mi", "foot": "ft", "feet": "ft", "inch": "in", "inches": "in",
        "byte": "B", "bytes": "B", "kilobyte": "KB", "kilobytes": "KB",
        "megabyte": "MB", "megabytes": "MB", "meg": "MB", "megs": "MB",
        "gigabyte": "GB", "gigabytes": "GB", "gig": "GB", "gigs": "GB",
        "terabyte": "TB", "terabytes": "TB",
        "hertz": "Hz", "kilohertz": "kHz", "megahertz": "MHz", "gigahertz": "GHz",
        "watt": "W", "watts": "W", "kilowatt": "kW", "kilowatts": "kW",
        "volt": "V", "volts": "V", "amp": "A", "amps": "A",
        "pixel": "px", "pixels": "px", "mph": "mph",
    ]

    private static let symbolsTable: [String: String] = [
        "at": "@", "dot": ".", "period": ".", "point": ".", "slash": "/", "backslash": "\\",
        "colon": ":", "dash": "-", "hyphen": "-", "minus": "-", "underscore": "_",
        "plus": "+", "hash": "#", "pound": "#", "question": "?", "equals": "=",
        "ampersand": "&", "tilde": "~",
    ]

    private static let webTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "ai", "co", "app", "edu", "gov",
        "ly", "gg", "xyz", "me", "uk", "ca", "de", "fr", "jp", "sh", "so", "to",
    ]

    private static let integerRegex = try! NSRegularExpression(pattern: "^(?:\\d{1,3}(?:,\\d{3})+|\\d+)$")
    private static let digitsRegex = try! NSRegularExpression(pattern: "^\\d+$")
    private static let digitRegex = try! NSRegularExpression(pattern: "^\\d$")
    private static let decimalRegex = try! NSRegularExpression(pattern: "^(?:\\d{1,3}(?:,\\d{3})+|\\d+)\\.\\d+$")
    private static let writtenRegex = try! NSRegularExpression(
        pattern: "^(?:[$\u{20ac}\u{a3}]?\\d[\\d,]*(?:\\.\\d+)?(?:%|k|st|nd|rd|th)?|\\d{1,2}:\\d{2}(?:am|pm)?)$"
    )
    private static let hostTLDRegex = try! NSRegularExpression(pattern: "[a-z0-9]\\.([a-z]{2,})$")
    private static let codeMarkRegex = try! NSRegularExpression(pattern: "[_/\\-.:@#=~+]")
    private static let identifierRegex = try! NSRegularExpression(pattern: "^[a-z][a-z0-9]*$")
    private static let leadRegex = try! NSRegularExpression(pattern: "^[(\\[{\"\u{201c}\u{2018}\u{2014}\u{2013}]+")
    private static let trailRegex = try! NSRegularExpression(pattern: "[,.?!:;)\\]}\u{201d}\u{2019}\"]+$")

    private static let quoteBracketScalars: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "{", "}", "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "`",
    ]
    private static let trailingPunctScalars: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let clockAnchors: Set<String> = ["hours", "local", "utc", "gmt", "est", "pst", "cet"]
    private static let scaleWords: Set<String> = ["hundred", "thousand", "million", "billion", "trillion"]
    /// Words before a lone "second" that make it the unit or a count, not 2nd ("a second", "per second").
    private static let secondCounters: Set<String> = ["a", "another", "each", "every", "one", "per", "split"]

    static func isDigitWord(_ word: String) -> Bool {
        if let value = onesTable[word] { return value < 10 }
        return false
    }

    private static func digitWord(_ word: String) -> UInt64? {
        guard let value = onesTable[word], value < 10 else { return nil }
        return value
    }

    static func isAmountWord(_ word: String) -> Bool {
        unitsTable[word] != nil || currenciesTable[word] != nil
    }

    /// Quotes and brackets off both ends, trailing punctuation off, lowercased (`itn.rs::norm`).
    static func norm(_ token: String) -> String {
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count && quoteBracketScalars.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && quoteBracketScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        while end > start && trailingPunctScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view).lowercased()
    }

    private static func norms(_ tokens: [String]) -> [String] {
        tokens.map(norm).filter { !$0.isEmpty }
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func parseDigits(_ text: String) -> UInt64? {
        UInt64(text.replacingOccurrences(of: ",", with: ""))
    }

    private static func grouped(_ value: UInt64) -> String {
        let digits = String(value)
        var out = ""
        let count = digits.count
        for (index, ch) in digits.enumerated() {
            if index > 0 && (count - index) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return out
    }

    private static func isDigitString(_ words: [String]) -> Bool {
        words.count >= 2 && words.allSatisfy { isDigitWord($0) || matches(digitRegex, $0) }
    }

    private static func digitString(_ words: [String]) -> String {
        words.map { word in
            if let value = digitWord(word) { return String(value) }
            return word
        }.joined()
    }

    private enum LastKind {
        case one, teen, ten, hundred, scale, num
    }

    private static func intWords(_ words: [String]) -> UInt64? {
        guard !words.isEmpty else { return nil }
        if words.count == 1 && matches(integerRegex, words[0]) {
            return parseDigits(words[0])
        }
        if isDigitString(words) {
            return nil
        }
        var total: UInt64 = 0
        var current: UInt64 = 0
        var last: LastKind?
        var any = false

        for word in words {
            if word == "and" {
                guard any, last == .hundred || last == .scale else { return nil }
                continue
            }
            if matches(digitsRegex, word) {
                guard last == nil, let parsed = UInt64(word) else { return nil }
                current = parsed
                last = .num
            } else if let value = onesTable[word] {
                if word == "oh" || last == .one || last == .teen || last == .num { return nil }
                if last == .ten && value >= 10 { return nil }
                let (sum, overflow) = current.addingReportingOverflow(value)
                guard !overflow else { return nil }
                current = sum
                last = value >= 10 ? .teen : .one
            } else if let value = tensTable[word] {
                if last == .one || last == .teen || last == .ten || last == .num { return nil }
                let (sum, overflow) = current.addingReportingOverflow(value)
                guard !overflow else { return nil }
                current = sum
                last = .ten
            } else if word == "hundred" {
                if last == .hundred { return nil }
                if current == 0 {
                    current = 100
                } else if current < 100 {
                    current *= 100
                } else {
                    return nil
                }
                last = .hundred
            } else if let scale = scalesTable[word] {
                if last == .scale { return nil }
                let factor = max(1, current)
                let (scaled, mulOverflow) = factor.multipliedReportingOverflow(by: scale)
                guard !mulOverflow else { return nil }
                let (sum, addOverflow) = total.addingReportingOverflow(scaled)
                guard !addOverflow else { return nil }
                total = sum
                current = 0
                last = .scale
            } else {
                return nil
            }
            any = true
        }
        guard any else { return nil }
        let (finalValue, overflow) = total.addingReportingOverflow(current)
        return overflow ? nil : finalValue
    }

    private struct ParsedNumber {
        let whole: UInt64?
        let written: String
    }

    private static func numberValue(_ words: [String]) -> ParsedNumber? {
        guard !words.isEmpty else { return nil }
        if words.count == 1 && matches(decimalRegex, words[0]) {
            return ParsedNumber(whole: nil, written: words[0].replacingOccurrences(of: ",", with: ""))
        }
        if let point = words.firstIndex(of: "point") {
            let left = Array(words[..<point])
            let right = Array(words[(point + 1)...])
            guard !right.isEmpty else { return nil }
            let leftValue: UInt64
            if left.isEmpty {
                leftValue = 0
            } else {
                guard let parsed = intWords(left) else { return nil }
                leftValue = parsed
            }
            var fraction = ""
            for word in right {
                if let digit = digitWord(word) {
                    fraction.append(String(digit))
                } else if matches(digitsRegex, word) {
                    fraction.append(word)
                } else {
                    return nil
                }
            }
            return ParsedNumber(whole: nil, written: "\(leftValue).\(fraction)")
        }
        guard let value = intWords(words) else { return nil }
        return ParsedNumber(whole: value, written: String(value))
    }

    private static func formatAmount(_ symbol: String, _ parsed: ParsedNumber) -> String {
        if let whole = parsed.whole {
            return whole >= 1000 ? "\(symbol)\(grouped(whole))" : "\(symbol)\(whole)"
        }
        return "\(symbol)\(parsed.written)"
    }

    private static func hour(_ word: String) -> UInt64? {
        guard let value = intWords([word]), (1...12).contains(value) else { return nil }
        return value
    }

    /// Formats `words` as `HH:MM` (or `H am`/`pm`) when anchored as a clock time (`itn/time.rs`).
    /// Requires an explicit time marker (am/pm, o'clock, hours/local/utc/gmt/timezone) or an
    /// unpunctuated preceding time preposition ("at", "by", "around", "until", "from", …) so bare
    /// two-number pairs in prose ("ten thirteen") stay as heard.
    private static func time(_ words: [String], timeLead: Bool, timeFollower: Bool) -> String? {
        guard words.count >= 2 else { return nil }
        var core = words
        var ampm = ""
        if let last = core.last, ["am", "pm", "a.m", "p.m"].contains(last) {
            ampm = core.removeLast().replacingOccurrences(of: ".", with: "")
        } else if core.count >= 3 {
            let tail0 = core[core.count - 2]
            let tail1 = core[core.count - 1]
            if (tail0 == "a" && tail1 == "m") || (tail0 == "p" && tail1 == "m") {
                ampm = tail0 + tail1
                core.removeLast(2)
            }
        }
        guard !core.isEmpty else { return nil }
        let clockAnchor = core.last.map { clockAnchors.contains($0) } ?? false
        if clockAnchor {
            core.removeLast()
        }
        func suffixed(_ text: String) -> String {
            ampm.isEmpty ? text : "\(text) \(ampm)"
        }
        let secondNorm = core.count >= 2 ? core[1].replacingOccurrences(of: "\u{2019}", with: "'") : ""
        if core.count == 2 && secondNorm == "o'clock" {
            return hour(core[0]).map { suffixed("\($0):00") }
        }
        if !ampm.isEmpty && core.count == 1 {
            return hour(core[0]).map { "\($0) \(ampm)" }
        }
        guard core.count >= 2 else { return nil }
        let explicitAnchor = !ampm.isEmpty || clockAnchor || timeFollower
        guard explicitAnchor || timeLead else { return nil }
        let split = core.count >= 3 && core[0] == "twenty" && ["one", "two", "three"].contains(core[1]) ? 2 : 1
        let hh: UInt64
        if ampm.isEmpty {
            guard let parsed = intWords(Array(core[..<split])), parsed <= 23 else { return nil }
            hh = parsed
        } else {
            guard let parsed = hour(core[0]) else { return nil }
            hh = parsed
        }
        if !explicitAnchor && (hh == 19 || hh == 20) {
            return nil
        }
        let rest = Array(core[split...])
        if rest[0] == "oh" && rest.count == 2 {
            // "four oh one" stays a digit string unless am or pm says it is a time.
            guard !ampm.isEmpty,
                  let mm = intWords(Array(rest.dropFirst())),
                  (1...9).contains(mm) else { return nil }
            return String(format: "%llu:%02llu %@", hh, mm, ampm)
        }
        let explicitMinutes = rest.count == 1
            && rest[0].utf8.count == 2
            && rest[0].utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        guard let mm = intWords(rest), mm <= 59, explicitMinutes || mm >= 10 else {
            return nil
        }
        return suffixed(String(format: "%llu:%02llu", hh, mm))
    }

    /// A NUMBER span: amounts, percentages, times, ordinals, digit strings, and cardinals.
    static func number(_ tokens: [String]) -> String? {
        numberInContext(tokens, prev: nil, next: nil)
    }

    private static func numberInContext(_ tokens: [String], prev: String?, next: String?) -> String? {
        let normalized = norms(tokens)
        let count = normalized.count
        guard count > 0 else { return nil }
        // "[one] hundred": half of a number the model cut short stays as heard.
        if let next, scaleWords.contains(norm(next)) {
            return nil
        }
        if count == 1 && matches(writtenRegex, normalized[0]) {
            return tokens[0]
        }
        if count >= 4 && (normalized[count - 1] == "cent" || normalized[count - 1] == "cents") {
            if let at = normalized.firstIndex(where: { currenciesTable[$0] != nil }), at > 0 {
                let symbol = currenciesTable[normalized[at]] ?? ""
                var centsSlice = Array(normalized[(at + 1)..<(count - 1)])
                if centsSlice.first == "and" {
                    centsSlice.removeFirst()
                }
                if let whole = intWords(Array(normalized[..<at])),
                   let cents = intWords(centsSlice),
                   cents < 100 {
                    let wholeText = whole >= 1000 ? grouped(whole) : String(whole)
                    return String(format: "%@%@.%02llu", symbol, wholeText, cents)
                }
            }
        }
        if count >= 2,
           let symbol = currenciesTable[normalized[count - 1]],
           let parsed = numberValue(Array(normalized[..<(count - 1)])) {
            return formatAmount(symbol, parsed)
        }
        if count >= 2,
           normalized[count - 1] == "percent" || normalized[count - 1] == "percentage",
           let parsed = numberValue(Array(normalized[..<(count - 1)])) {
            return "\(parsed.written)%"
        }
        let timeLead = prev.map(CleanupV3Clock.isTimeLead) ?? false
        let timeFollower = next.map(CleanupV3Clock.isTimeFollower) ?? false
        if let time = time(normalized, timeLead: timeLead, timeFollower: timeFollower) {
            return time
        }
        if let ordinal = ordinalsTable[normalized[count - 1]] {
            if count == 1 {
                // "the second one" and "a second" stay prose.
                let nextWord = next.map(norm)
                if nextWord == "one" || nextWord == "ones"
                    || normalized[0] == "second" && prev.map({ secondCounters.contains(norm($0)) }) == true {
                    return nil
                }
                return "\(ordinal.value)\(ordinal.suffix)"
            }
            if let prefix = intWords(Array(normalized[..<(count - 1)])) {
                let (sum, overflow) = prefix.addingReportingOverflow(ordinal.value)
                return overflow ? nil : "\(sum)\(ordinal.suffix)"
            }
        }
        if count >= 2,
           normalized[count - 1] == "k" || normalized[count - 1] == "grand",
           let value = intWords(Array(normalized[..<(count - 1)])) {
            return "\(value)k"
        }
        if isDigitString(normalized) {
            return digitString(normalized)
        }
        // "twelve oh eight" is 1208.
        if count >= 3 && normalized[count - 2] == "oh" {
            let last = normalized[count - 1]
            let digit: UInt64? = digitWord(last) ?? (matches(digitRegex, last) ? UInt64(last) : nil)
            if let prefix = intWords(Array(normalized[..<(count - 2)])),
               let digit,
               (10...99).contains(prefix) {
                return "\(prefix)0\(digit)"
            }
        }
        return numberValue(normalized)?.written
    }

    static func unit(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        let count = normalized.count
        guard count >= 2 else { return nil }
        if count >= 3,
           normalized[count - 2] == "degree" || normalized[count - 2] == "degrees",
           normalized[count - 1] == "fahrenheit" || normalized[count - 1] == "celsius",
           let parsed = numberValue(Array(normalized[..<(count - 2)])) {
            let scale = normalized[count - 1] == "fahrenheit" ? "\u{b0}F" : "\u{b0}C"
            return "\(parsed.written) \(scale)"
        }
        guard let written = unitsTable[normalized[count - 1]],
              let parsed = numberValue(Array(normalized[..<(count - 1)])) else {
            return nil
        }
        if ["second", "minute", "hour", "milligram"].contains(normalized[count - 1]),
           let whole = parsed.whole, whole != 1 {
            return nil
        }
        return "\(parsed.written) \(written)"
    }

    private static func symbolJoin(_ words: [String]) -> String {
        var out = ""
        var index = 0
        while index < words.count {
            let word = words[index]
            let next = index + 1 < words.count ? words[index + 1] : nil
            if word == "forward" && next == "slash" {
                out.append("/")
                index += 2
                continue
            }
            if word == "colon" && next == "colon" {
                out.append("::")
                index += 2
                continue
            }
            out.append(symbolsTable[word] ?? word)
            index += 1
        }
        return out
    }

    static func email(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        guard !normalized.isEmpty else { return nil }
        let atIndex = normalized.firstIndex(of: "at")
        if atIndex == nil && !normalized.joined().contains("@") {
            return nil
        }
        if let atIndex {
            let local = Array(normalized[..<atIndex])
            guard !local.isEmpty else { return nil }
            if local.count >= 2 {
                for i in 0..<(local.count - 1) {
                    if symbolsTable[local[i]] == nil && symbolsTable[local[i + 1]] == nil {
                        return nil
                    }
                }
            }
        }
        let joined = symbolJoin(normalized)
        guard joined.filter({ $0 == "@" }).count == 1,
              let atPos = joined.firstIndex(of: "@") else {
            return nil
        }
        let local = joined[..<atPos]
        let domain = joined[joined.index(after: atPos)...]
        guard !local.isEmpty, domain.contains("."),
              let lastDot = domain.lastIndex(of: ".") else {
            return nil
        }
        let tld = domain[domain.index(after: lastDot)...]
        guard tld.unicodeScalars.count >= 2 && tld.unicodeScalars.allSatisfy(\.properties.isAlphabetic) else {
            return nil
        }
        return joined
    }

    static func url(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        guard !normalized.isEmpty else { return nil }
        let joined = symbolJoin(normalized)
        let hasScheme = joined.hasPrefix("http://") || joined.hasPrefix("https://") || joined.hasPrefix("www.")
        let host = String(joined.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let nsHost = host as NSString
        let bare: Bool
        if let match = hostTLDRegex.firstMatch(in: host, options: [], range: NSRange(location: 0, length: nsHost.length)),
           let tldRange = Range(match.range(at: 1), in: host) {
            let tld = String(host[tldRange])
            bare = webTLDs.contains(tld) && (joined.contains("/") || normalized.contains("dot"))
        } else {
            bare = false
        }
        return (hasScheme || bare) ? joined : nil
    }

    // MARK: CODE spans (`itn/code.rs`)
    //
    // Closed grammar for model-tagged CODE spans: spoken symbol joins (`foo_bar`, `src/main.rs`,
    // `--dry-run`, `@/components`, `foo::bar`) and spoken lowerCamelCase identifiers (`useState`,
    // `getUserById`, "camel case foo bar"). Ordinary English prose that the neural span head
    // mislabels as CODE ("tuple variant", "blank fill blank file", "tokens rose", "extra slash
    // icon") lacks code syntax or identifier cues and returns nil so the caller keeps the words.

    private enum CodePiece: Equatable {
        case word(String)
        case symbol(String)

        var isSymbol: Bool {
            if case .symbol = self { true } else { false }
        }
    }

    private typealias SpokenWord = (raw: String, lower: String)

    /// UI, keyboard, and typography nouns that follow a symbol name in prose ("extra slash icon",
    /// "slash command", "forward slash key", "plus button", "minus sign", "hash mark").
    private static let symbolMetaNouns: Set<String> = [
        "badge", "badges", "button", "buttons", "char", "character", "characters", "chars", "command",
        "commands", "delimiter", "delimiters", "glyph", "glyphs", "icon", "icons", "key", "keys",
        "literal", "literals", "mark", "marks", "menu", "menus", "operator", "operators", "pill", "pills",
        "prefix", "prefixes", "prompt", "prompts", "separator", "separators", "shortcut", "shortcuts",
        "sign", "signs", "stroke", "strokes", "suffix", "suffixes", "symbol", "symbols", "syntax",
        "token", "tokens",
    ]
    /// Determiners and prose adjectives that modify "slash" in English prose ("extra slash …",
    /// "trailing slash …", "weird slash …"), never a bare two-segment relative path `a/b`.
    private static let slashProseModifiers: Set<String> = [
        "a", "an", "bare", "broken", "double", "duplicate", "extra", "leading", "literal", "missing",
        "my", "our", "random", "single", "stray", "that", "the", "these", "this", "those", "trailing",
        "unexpected", "weird", "your",
    ]
    /// Function words, pronouns, auxiliaries, and prose adverbs that cannot appear inside an
    /// unprefixed spoken lowerCamelCase identifier.
    private static let proseCamelBlocklist: Set<String> = [
        "a", "already", "also", "although", "am", "an", "and", "are", "at", "be", "because", "been",
        "being", "but", "can", "could", "did", "do", "does", "even", "had", "have", "he", "her", "him",
        "his", "how", "i", "its", "just", "may", "me", "might", "must", "my", "no", "nor", "not",
        "only", "or", "our", "really", "shall", "she", "should", "so", "still", "that", "the", "their",
        "them", "these", "they", "this", "those", "though", "unless", "until", "us", "very", "was",
        "we", "were", "what", "when", "where", "whether", "which", "while", "who", "whom", "whose",
        "why", "will", "would", "yet", "you", "your",
    ]
    /// Clause words right after "camel case" when the speaker discusses camelCase in prose
    /// ("camel case in TypeScript", "camel case or snake case").
    private static let explicitCamelHeadBlocklist: Set<String> = [
        "a", "an", "and", "are", "because", "but", "could", "for", "if", "in", "of", "or", "should",
        "that", "the", "this", "versus", "vs", "was", "were", "when", "where", "which", "while",
        "will", "with", "without", "would",
    ]
    /// Math and prose nouns after "dot" ("dot product", "dot notation", "dot matrix") that are never
    /// field accesses or extensions.
    private static let dotProseNouns: Set<String> = [
        "matrices", "matrix", "notation", "notations", "pitch", "plot", "plots", "product", "products",
    ]
    /// Dotfiles and file extensions allowed as a bare leading ".word" ("dot env" is ".env"), while
    /// ordinary prose ("dot products", "dot word") stays as heard.
    private static let leadingDotAllowlist: Set<String> = [
        "bashrc", "cargo", "clangd", "config", "cpp", "css", "csv", "dockerignore", "editorconfig",
        "env", "eslintrc", "gguf", "git", "gitattributes", "github", "gitignore", "gitmodules", "go",
        "gz", "hpp", "htaccess", "html", "ini", "java", "js", "json", "jsx", "kt", "local", "lock",
        "log", "lua", "mailmap", "md", "mjs", "mp3", "mp4", "nix", "npmrc", "nvmrc", "onnx", "pdf",
        "php", "png", "prettierrc", "py", "rb", "rs", "rustfmt", "scss", "sh", "sql", "ssh", "svg",
        "swift", "tar", "toml", "ts", "tsx", "txt", "vimrc", "wasm", "wav", "webp", "xml", "yaml",
        "yml", "zig", "zip", "zshrc",
    ]
    /// React and UI hook stems for "use …" spans.
    private static let reactHookStems: Set<String> = [
        "atom", "auth", "callback", "context", "debug", "deferred", "dispatch", "effect", "field",
        "focus", "form", "history", "hover", "id", "imperative", "knobs", "locale", "location", "memo",
        "motion", "mutation", "navigate", "optimistic", "params", "portal", "query", "reducer", "ref",
        "route", "router", "selector", "signal", "spring", "state", "store", "theme", "transition",
    ]
    private static let casingStyles: Set<String> = ["camel", "snake", "kebab", "pascal", "title", "upper", "lower"]
    private static let lookupVerbs: Set<String> = [
        "get", "find", "fetch", "load", "select", "query", "delete", "remove", "lookup", "filter", "sort",
        "group",
    ]
    private static let accessorObjects: Set<String> = [
        "attribute", "immediate", "interval", "item", "property", "state", "timeout",
    ]
    private static let handlerEvents: Set<String> = [
        "blur", "change", "click", "close", "focus", "input", "keydown", "keypress", "keyup", "mousedown",
        "mousemove", "mouseup", "press", "submit",
    ]
    private static let handlerDevices: Set<String> = ["key", "mouse", "pointer", "touch"]
    private static let handlerActions: Set<String> = ["down", "enter", "leave", "move", "press", "up"]

    private static func codeSymbol(_ word: String) -> String? {
        switch word {
        case "dot": "."
        case "slash": "/"
        case "backslash": "\\"
        case "colon": ":"
        case "dash", "hyphen", "minus": "-"
        case "underscore": "_"
        case "plus": "+"
        case "hash": "#"
        case "equals": "="
        case "ampersand": "&"
        case "tilde": "~"
        default: nil
        }
    }

    private static func codePieces(_ norms: [String]) -> [CodePiece] {
        let hasSlash = norms.contains("slash")
        var pieces: [CodePiece] = []
        var index = 0
        while index < norms.count {
            let word = norms[index]
            let next = index + 1 < norms.count ? norms[index + 1] : nil
            if word == "forward" && next == "slash" {
                pieces.append(.symbol("/"))
                index += 2
                continue
            }
            if word == "colon" && next == "colon" {
                pieces.append(.symbol("::"))
                index += 2
                continue
            }
            if index == 0 && word == "at" && hasSlash {
                pieces.append(.symbol("@"))
                index += 1
                continue
            }
            pieces.append(codeSymbol(word).map(CodePiece.symbol) ?? .word(word))
            index += 1
        }
        return pieces
    }

    private static func symbolCode(_ norms: [String]) -> String? {
        let pieces = codePieces(norms)
        let symbolCount = pieces.filter(\.isSymbol).count
        guard symbolCount > 0, pieces.count >= 2 else { return nil }
        for (left, right) in zip(pieces, pieces.dropFirst()) {
            if case .word(let a) = left, case .word(let b) = right {
                let spelled = a.utf8.count == 1 && (b.utf8.count == 1 || b.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 })
                if !spelled {
                    return nil
                }
            }
        }
        for (left, right) in zip(pieces, pieces.dropFirst()) {
            if case .symbol(".") = left, case .word(let noun) = right, dotProseNouns.contains(noun) {
                return nil
            }
        }
        let embeddedCode = pieces.contains { piece in
            if case .word(let word) = piece { matches(codeMarkRegex, word) } else { false }
        }
        if !embeddedCode, case .symbol(".") = pieces[0], case .word(let right) = pieces[1],
           right.utf8.count > 1, !leadingDotAllowlist.contains(right) {
            return nil
        }
        if symbolCount == 1 && !embeddedCode {
            if pieces.last?.isSymbol == true {
                return nil
            }
            if pieces.count == 2, case .word(let right) = pieces[1], symbolMetaNouns.contains(right) {
                return nil
            }
            if pieces.count == 3, case .word(let left) = pieces[0], case .symbol(let symbol) = pieces[1],
               case .word(let right) = pieces[2], symbol != "_", symbol != "::" {
                if symbolMetaNouns.contains(right)
                    || symbol == "/" && slashProseModifiers.contains(left)
                    || symbol == "." && ["a", "an", "the", "these", "those"].contains(left) {
                    return nil
                }
            }
        }
        let joined = pieces.map { piece in
            switch piece {
            case .word(let text), .symbol(let text): text
            }
        }.joined()
        return matches(codeMarkRegex, joined) ? joined : nil
    }

    /// A word with quotes and brackets off both ends and trailing punctuation off, case kept.
    private static func trimmedCore(_ raw: String) -> Substring {
        let quotes: Set<Character> = ["\"", "'", "(", ")", "[", "]", "{", "}", "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "`"]
        let marks: Set<Character> = [",", ".", "?", "!", ";", ":"]
        var core = Substring(raw).drop { quotes.contains($0) }
        while let last = core.last, quotes.contains(last) {
            core = core.dropLast()
        }
        while let last = core.last, marks.contains(last) {
            core = core.dropLast()
        }
        return core
    }

    private static func hasInternalUpper(_ raw: String) -> Bool {
        let scalars = Array(trimmedCore(raw).unicodeScalars)
        return zip(scalars, scalars.dropFirst()).contains { $0.properties.isLowercase && $1.properties.isUppercase }
    }

    private static func hasCasingStyleTail(_ words: [SpokenWord]) -> Bool {
        zip(words, words.dropFirst()).contains { $1.lower == "case" && casingStyles.contains($0.lower) }
    }

    private static func lowerCamel(_ words: [SpokenWord]) -> String {
        var out = ""
        for (index, word) in words.enumerated() {
            if hasInternalUpper(word.raw) {
                let core = trimmedCore(word.raw)
                if let first = core.first {
                    out += index == 0 ? first.lowercased() : first.uppercased()
                    out += core.dropFirst()
                    continue
                }
            }
            out += index == 0 ? word.lower : word.lower.prefix(1).uppercased() + word.lower.dropFirst()
        }
        return out
    }

    private static func isUnprefixedCamelIdentifier(_ words: [SpokenWord]) -> Bool {
        guard (2...6).contains(words.count),
              words.allSatisfy({ matches(identifierRegex, $0.lower) }),
              !hasCasingStyleTail(words),
              !words.contains(where: { proseCamelBlocklist.contains($0.lower) }),
              Set(words.map(\.lower)).count == words.count else {
            return false
        }
        if words.contains(where: { hasInternalUpper($0.raw) }) {
            return true
        }
        let head = words[0].lower
        let tail = words.dropFirst().map(\.lower)
        if head == "use" {
            return tail.contains(where: reactHookStems.contains)
                || words.count >= 3 && (tail[0] == "layout" && tail[1] == "effect"
                    || (tail[0] == "local" || tail[0] == "session") && tail[1] == "storage")
        }
        if (head == "get" || head == "set") && words.count == 2 {
            return accessorObjects.contains(tail[0])
        }
        if lookupVerbs.contains(head) && words.count >= 4 {
            return words[2..<(words.count - 1)].contains { $0.lower == "by" }
        }
        if head == "on" || head == "handle" {
            if words.count == 2 {
                return handlerEvents.contains(tail[0])
            }
            if words.count == 3 {
                return handlerDevices.contains(tail[0]) && handlerActions.contains(tail[1])
            }
        }
        return false
    }

    /// A CODE span: "foo underscore bar" is `foo_bar`, "use state" is `useState`.
    static func code(_ tokens: [String]) -> String? {
        let words: [SpokenWord] = tokens.compactMap { token in
            let lower = norm(token)
            return lower.isEmpty ? nil : (token, lower)
        }
        guard !words.isEmpty else { return nil }
        let normalized = words.map(\.lower)
        if let joined = symbolCode(normalized) {
            return joined
        }
        // Never fall through to camelCase if any spoken code symbol was present.
        if codePieces(normalized).contains(where: \.isSymbol) {
            return nil
        }
        let explicitRest: ArraySlice<SpokenWord>?
        if words.count >= 2 && normalized[0] == "camel" && normalized[1] == "case" {
            explicitRest = words[2...]
        } else if words.count >= 3 && normalized[0] == "lower" && normalized[1] == "camel" && normalized[2] == "case" {
            explicitRest = words[3...]
        } else if normalized[0] == "camelcase" {
            explicitRest = words[1...]
        } else {
            explicitRest = nil
        }
        if let explicitRest {
            let rest = Array(explicitRest)
            if (2...6).contains(rest.count),
               rest.allSatisfy({ matches(identifierRegex, $0.lower) }),
               !hasCasingStyleTail(rest),
               !explicitCamelHeadBlocklist.contains(rest[0].lower) {
                return lowerCamel(rest)
            }
            return nil
        }
        return isUnprefixedCamelIdentifier(words) ? lowerCamel(words) : nil
    }

    private static func formatInContext(
        _ kind: CleanupV3SpanKind, tokens: [String], prev: String?, next: String?
    ) -> String? {
        switch kind {
        case .number: numberInContext(tokens, prev: prev, next: next)
        case .unit: unit(tokens)
        case .email: email(tokens)
        case .url: url(tokens)
        case .code: code(tokens)
        }
    }

    /// Formats `tokens` under `kind` with the punctuation around the span kept ("(two hundred
    /// fifty dollars)," is "($250),"), consulting the surviving words beside it so partial number
    /// runs ("[one] hundred"), prose ordinals ("the [second] one"), and unanchored two-number pairs
    /// ("ten thirteen") stay prose.
    static func formatWithContext(
        _ kind: CleanupV3SpanKind, tokens: [String], prev: String? = nil, next: String? = nil
    ) -> String? {
        guard !tokens.isEmpty else { return formatInContext(kind, tokens: tokens, prev: prev, next: next) }
        var cores = tokens
        var lead = ""
        let first = cores[0]
        let nsFirst = first as NSString
        if let found = leadRegex.firstMatch(in: first, options: [], range: NSRange(location: 0, length: nsFirst.length)),
           found.range.length < nsFirst.length,
           let range = Range(found.range, in: first) {
            lead = String(first[range])
            cores[0] = String(first[range.upperBound...])
        }
        let lastIndex = cores.count - 1
        let last = cores[lastIndex]
        let nsLast = last as NSString
        var trail = ""
        if let found = trailRegex.firstMatch(in: last, options: [], range: NSRange(location: 0, length: nsLast.length)),
           found.range.length < nsLast.length,
           let range = Range(found.range, in: last) {
            trail = String(last[range])
            cores[lastIndex] = String(last[..<range.lowerBound])
        }
        let clauseMarks: Set<Character> = [",", ".", "?", "!", ";", ":"]
        let closers: Set<Character> = ["\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}"]
        let prevInClause = prev.flatMap { word in
            word.reversed().first { !closers.contains($0) }.map(clauseMarks.contains) == true ? nil : word
        }
        let nextInClause = trail.contains(where: clauseMarks.contains) ? nil : next
        return formatInContext(kind, tokens: cores, prev: prevInClause, next: nextInClause)
            .map { "\(lead)\($0)\(trail)" }
    }
}