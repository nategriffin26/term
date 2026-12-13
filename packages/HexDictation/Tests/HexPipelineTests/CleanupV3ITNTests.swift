// Ported from desktop Hex's src/dictation/cleanup/v2/itn_tests.rs and the tests in
// src/dictation/cleanup/v2/clock.rs, which Hex iOS did not carry.
import XCTest
@testable import HexPipeline

final class CleanupV3ITNTests: XCTestCase {
    private func words(_ spoken: String) -> [String] {
        spoken.split(separator: " ").map(String.init)
    }

    func testNumbersAreWrittenAsDigits() {
        for (spoken, written) in [
            ("eight eight four one", "8841"),
            ("four oh one seven", "4017"),
            ("twenty four hundred", "2400"),
            ("two hundred fifty", "250"),
            ("one thousand two hundred", "1200"),
            ("forty two", "42"),
            ("three point five", "3.5"),
            ("zero point zero five", "0.05"),
            ("twenty four hundred dollars", "$2,400"),
            ("five hundred dollars", "$500"),
            ("forty two dollars and fifty cents", "$42.50"),
            ("twenty euros", "\u{20ac}20"),
            ("eighty pounds", "\u{a3}80"),
            ("twenty percent", "20%"),
            ("three point five percent", "3.5%"),
            ("seven thirty local", "7:30"),
            ("seven thirty pm", "7:30 pm"),
            ("seven oh five am", "7:05 am"),
            ("nine o'clock", "9:00"),
            ("twenty first", "21st"),
            ("ninth", "9th"),
            ("fifty k", "50k"),
            ("twelve oh eight", "1208"),
            ("twenty oh four", "2004"),
            ("twelve oh eight pm", "12:08 pm"),
            ("one million two hundred thousand", "1200000"),
            ("three billion dollars", "$3,000,000,000"),
        ] {
            XCTAssertEqual(CleanupV3ITN.number(words(spoken)), written, spoken)
        }
    }

    func testANumberItDoesNotRecogniseStaysAsHeard() {
        for spoken in ["hello world", "foo dollars", "two two hundred", "hundred hundred"] {
            XCTAssertNil(CleanupV3ITN.number(words(spoken)), spoken)
        }
        // Past the integer width there is no amount to write.
        XCTAssertNil(CleanupV3ITN.number([String(repeating: "9", count: 45), "dollars"]))
    }

    func testUnitsAreWrittenWithTheirAbbreviation() {
        for (spoken, written) in [
            ("two hundred fifty milliseconds", "250 milliseconds"),
            ("fifty megabytes", "50 MB"),
            ("four gigabytes", "4 GB"),
            ("seventy two degrees fahrenheit", "72 \u{b0}F"),
            ("twenty one degrees celsius", "21 \u{b0}C"),
            ("twelve kilograms", "12 kg"),
            ("five kilometers", "5 km"),
            ("sixty seconds", "60 seconds"),
            ("ten minutes", "10 minutes"),
            ("twenty five milligrams", "25 milligrams"),
            ("three point five gigahertz", "3.5 GHz"),
            ("one second", "1 second"),
        ] {
            XCTAssertEqual(CleanupV3ITN.unit(words(spoken)), written, spoken)
        }
        for spoken in ["many milliseconds", "five bananas", "twenty second"] {
            XCTAssertNil(CleanupV3ITN.unit(words(spoken)), spoken)
        }
    }

    func testEmailsAreJoinedAtTheirSpokenSymbols() {
        for (spoken, written) in [
            ("john at foo dot com", "john@foo.com"),
            ("priya dot raman at northwind dot io", "priya.raman@northwind.io"),
            ("priya.raman at northwind.io", "priya.raman@northwind.io"),
            ("alice underscore chen at example dot org", "alice_chen@example.org"),
            ("ops at northwind.io", "ops@northwind.io"),
        ] {
            XCTAssertEqual(CleanupV3ITN.email(words(spoken)), written, spoken)
        }
        for spoken in ["meet at noon", "at foo dot com", "be ops at northwind.io"] {
            XCTAssertNil(CleanupV3ITN.email(words(spoken)), spoken)
        }
    }

    func testLinksAreJoinedAtTheirSpokenSymbols() {
        for (spoken, written) in [
            ("foo dot com slash docs", "foo.com/docs"),
            ("https colon slash slash docs dot example dot com slash v2", "https://docs.example.com/v2"),
            ("w w w dot example dot org", "www.example.org"),
            ("northwind.io slash api slash streams", "northwind.io/api/streams"),
        ] {
            XCTAssertEqual(CleanupV3ITN.url(words(spoken)), written, spoken)
        }
        XCTAssertNil(CleanupV3ITN.url(words("hello world")))
    }

    func testCodeIsJoinedAndSpokenIdentifiersAreCamelCased() {
        for (spoken, written) in [
            ("foo underscore bar", "foo_bar"),
            ("billing dot t s", "billing.ts"),
            ("src slash main dot r s", "src/main.rs"),
            ("dash dash dry dash run", "--dry-run"),
            ("use state", "useState"),
            ("get user by id", "getUserById"),
            ("at slash", "@/"),
            ("at slash components", "@/components"),
            ("tilde slash", "~/"),
            ("dot dot slash", "../"),
            ("foo colon colon bar", "foo::bar"),
        ] {
            XCTAssertEqual(CleanupV3ITN.code(words(spoken)), written, spoken)
        }
        XCTAssertNil(CleanupV3ITN.code(words("single")))
    }

    func testThePunctuationAroundASpanStaysWithIt() {
        XCTAssertEqual(CleanupV3ITN.formatWithContext(.number, tokens: words("(two hundred fifty dollars),")), "($250),")
        XCTAssertEqual(
            CleanupV3ITN.formatWithContext(.email, tokens: words("\u{201c}ops at northwind.io.\u{201d}")),
            "\u{201c}ops@northwind.io.\u{201d}"
        )
        XCTAssertNil(CleanupV3ITN.formatWithContext(.number, tokens: words("hello,")))
    }

    func testExplicitMinutesAllowTwentyFourHourTimes() {
        XCTAssertEqual(CleanupV3ITN.number(["twenty", "thirty", "hours"]), "20:30")
        for (lead, spoken, expected) in [
            ("at", ["seven", "thirty"], "7:30"),
            ("by", ["ten", "thirteen"], "10:13"),
            ("around", ["twenty", "three", "thirty"], "23:30"),
            ("until", ["23", "59"], "23:59"),
            ("from", ["zero", "30"], "0:30"),
            ("at", ["18", "05"], "18:05"),
            ("by", ["18", "00"], "18:00"),
        ] {
            XCTAssertEqual(CleanupV3ITN.formatWithContext(.number, tokens: spoken, prev: lead), expected, "\(lead) \(spoken)")
            // Without a clock anchor or time preposition, bare pairs stay prose.
            XCTAssertNil(CleanupV3ITN.number(spoken), "unanchored \(spoken)")
        }
        XCTAssertEqual(CleanupV3ITN.number(["twenty", "one"]), "21")
        XCTAssertNil(CleanupV3ITN.number(["twenty", "thirty", "pm"]))
    }

    func testSpokenYearsAndContextGuardedNumbersStayProse() {
        for spoken in [["twenty", "twenty", "six"], ["nineteen", "forty", "five"], ["twenty", "twenty"], ["ten", "thirteen"]] {
            XCTAssertFalse(CleanupV3ITN.number(spoken)?.contains(":") ?? false, "\(spoken)")
        }
        // Prepositions like "by" or "before" must not turn 19xx/20xx years into 24h clocks.
        XCTAssertNil(CleanupV3ITN.formatWithContext(.number, tokens: ["twenty", "thirty"], prev: "by"))
        XCTAssertEqual(CleanupV3ITN.number(["seven", "thirty", "a.m."]), "7:30 am")
        XCTAssertEqual(CleanupV3ITN.number(["seven", "thirty", "p.m."]), "7:30 pm")
        // Partial cardinals before scale words and standalone ordinals before "one" stay prose.
        for scale in ["hundred", "thousand", "million", "billion"] {
            XCTAssertNil(CleanupV3ITN.formatWithContext(.number, tokens: ["one"], prev: "are", next: scale), scale)
        }
        XCTAssertNil(CleanupV3ITN.formatWithContext(.number, tokens: ["second"], prev: "the", next: "one"))
        XCTAssertNil(CleanupV3ITN.formatWithContext(.number, tokens: ["second"], prev: "a", next: "please"))
        XCTAssertEqual(CleanupV3ITN.formatWithContext(.number, tokens: ["one", "hundred", "percent"]), "100%")
    }

    /// Desktop's version also checks its tables are sorted for binary search; these are sets.
    func testCodeRejectsPlainEnglishProseSpans() {
        for prose in [
            "blank fill blank file",
            "blank fill blank file rule",
            "tuple variant",
            "tuple variant would be great",
            "tokens rose",
            "token count",
            "why did tokens rose rise",
            "why did token count rise",
            "extra slash icon",
            "weird extra slash icon",
            "slash icon",
            "extra slash",
            "slash",
            "slash command",
            "forward slash key",
            "plus button",
            "look at main",
            "camel case",
            "camel case identifier",
            "camel case in typescript",
            "camel case or snake case",
            "use camel case",
            "use tuple variant",
            "on hover",
            "dot product",
            "dot products",
            "vector dot product",
            "matrix dot products",
            "dot notation",
            "dot matrix",
            "dot word",
            "dot summary",
            "the dot release",
        ] {
            XCTAssertNil(CleanupV3ITN.code(words(prose)), prose)
        }

        for (spoken, written) in [
            ("foo slash bar", "foo/bar"),
            ("src slash main dot rs", "src/main.rs"),
            ("api underscore key", "api_key"),
            ("dot env", ".env"),
            ("dot gitignore", ".gitignore"),
            ("dot rs", ".rs"),
            ("camel case foo bar", "fooBar"),
            ("camel case tuple variant", "tupleVariant"),
            ("camelCase blank fill", "blankFill"),
            ("lower camel case token count", "tokenCount"),
            ("set state", "setState"),
            ("on key down", "onKeyDown"),
            ("get userId", "getUserId"),
        ] {
            XCTAssertEqual(CleanupV3ITN.code(words(spoken)), written, spoken)
        }
    }

    // MARK: Clock times (clock.rs)

    func testADottedClockTimeGetsAColonAndAnAmountKeepsItsDot() {
        for (heard, want) in [
            ("Let's meet on Thursday at 2.30.", "Let's meet on Thursday at 2:30."),
            ("Call me at 10.15 tomorrow", "Call me at 10:15 tomorrow"),
            ("done by 4.45, then lunch", "done by 4:45, then lunch"),
            ("Lunch is 12.30 pm", "Lunch is 12:30 pm"),
            ("Dinner at 7.05pm.", "Dinner at 7:05pm."),
            ("7.05PM", "7:05PM"),
            ("(2.30pm)", "(2:30pm)"),
            ("from 09 to\t08,  30", "from 09:00 to\t08:30"),
            ("from 10 to 12, 15 to 17, 30 local", "from 10:00 to 12:15 to 17, 30 local"),
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(heard), want, heard)
        }
        for kept in [
            "Upgrade to version 2.30 today",
            "Release v2.30 shipped at v2.30",
            "Memory peaked at 2.30 GB",
            "Build pinned at 2.30",
            "The pole is at 2.30 meters",
            "It costs $2.30 now",
            "Shares trading at 2.30 today",
            "Sold at 2.30 a share",
            "Rates at 0.50 percent",
            "Pi is about 3.14",
            "We ran at 2.305 load",
            "Done at. 2.30 left",
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(kept), kept, kept)
        }
    }

    func testMilitaryAndSplitRangeClocksRequireTimeContext() {
        for (raw, want) in [
            ("at 0000", "at 00:00"),
            ("before 1800?", "before 18:00?"),
            ("after 0930", "after 09:30"),
            ("2030 your time", "20:30 your time"),
            ("from 18 to 20, 30", "from 18:00 to 20:30"),
            ("9 to 17, 30 local", "9:00 to 17:30 local"),
            ("between 0 through 23, 05 utc", "between 0:00 through 23:05 utc"),
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(raw), want, raw)
        }
        for raw in [
            "1800",
            "in 2026",
            "before 2024",
            "by 2030",
            "from 2019 to 2024",
            "buffer at 2048",
            "since 1800",
            "year 2026 local",
            "port 1800",
            "rfc 1800 utc",
            "iso 2030",
            "over 1800",
            "under 1800",
            "at 1800 people",
            "at 1800, words",
            "by 1800 lines",
            "at 1800 ms",
            "at 1800 px",
            "at 1800 bytes",
            "at 1800 dollars",
            "trading at 1800",
            "at 2400",
            "at 2360",
            "at 9999",
            "at. 1800",
            "18 to 20, 30",
            "from 18 to 20, 30 people",
            "from 18 to 24, 30",
            "from 18 to 20, 60",
            "from 18 to 20, 31",
            "from 18 to 20, 5",
            "in 18 to 20, 30 local",
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(raw), raw, raw)
        }
    }
}
