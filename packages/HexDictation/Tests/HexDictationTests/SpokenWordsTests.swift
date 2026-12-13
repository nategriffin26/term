// Word times from an engine's pieces of text: Parakeet's SentencePiece tokens and Apple Speech's runs.
@testable import HexDictation
import XCTest

final class SpokenWordsTests: XCTestCase {
    private func piece(_ text: String, _ start: Double, _ end: Double) -> SpokenWords.Piece {
        SpokenWords.Piece(text: text, start: start, end: end)
    }

    /// FluidAudio writes SentencePiece's boundary marker as a leading space, and the raw marker may arrive too.
    func testPiecesJoinIntoWordsOnTheBoundaryMarker() {
        let words = SpokenWords.merge([
            piece(" put", 0.08, 0.24),
            piece("▁this", 0.24, 0.48),
            piece(" over", 0.56, 0.72),
            piece(" he", 0.88, 0.96),
            piece("re", 0.96, 1.04),
            piece(".", 1.04, 1.12),
        ])
        XCTAssertEqual(words, [
            DictationWord(text: "put", start: 0.08, end: 0.24),
            DictationWord(text: "this", start: 0.24, end: 0.48),
            DictationWord(text: "over", start: 0.56, end: 0.72),
            DictationWord(text: "here.", start: 0.88, end: 1.12),
        ])
    }

    func testAWordSplitAcrossSeveralPiecesSpansFirstStartToLastEnd() {
        let words = SpokenWords.merge([
            piece(" Quill", 1.0, 1.2),
            piece("brook", 1.2, 1.4),
            piece("'s", 1.6, 1.68),
        ])
        XCTAssertEqual(words, [DictationWord(text: "Quillbrook's", start: 1.0, end: 1.68)])
    }

    func testTheFirstPieceNeedsNoBoundaryMarker() {
        let words = SpokenWords.merge([piece("this", 0, 0.2), piece(" one", 0.3, 0.5)])
        XCTAssertEqual(words.map(\.text), ["this", "one"])
        XCTAssertEqual(words.map(\.start), [0, 0.3])
    }

    /// Sentence punctuation after a marker still belongs to the word before it; an opening bracket does not.
    func testPunctuationAfterABoundaryMarkerStaysWithTheWordBefore() {
        let words = SpokenWords.merge([
            piece(" Wait", 0, 0.2),
            piece("▁,", 0.2, 0.28),
            piece(" (okay", 0.4, 0.6),
            piece("▁?", 0.6, 0.68),
        ])
        XCTAssertEqual(words, [
            DictationWord(text: "Wait,", start: 0, end: 0.28),
            DictationWord(text: "(okay?", start: 0.4, end: 0.68),
        ])
    }

    /// A lone marker or run of spaces only ends the word before it and takes no time of its own.
    func testASpaceByItselfIsOnlyABoundary() {
        let words = SpokenWords.merge([
            piece("this", 0, 0.2),
            piece(" ", 0.2, 0.2),
            piece("that", 0.3, 0.5),
            piece("▁", 0.5, 0.5),
        ])
        XCTAssertEqual(words, [
            DictationWord(text: "this", start: 0, end: 0.2),
            DictationWord(text: "that", start: 0.3, end: 0.5),
        ])
    }

    /// Apple Speech's runs: spaces inside or beside a run, and one run holding several words.
    func testARunWithSeveralWordsSplitsItsTimeByCharacter() {
        let words = SpokenWords.merge([
            piece("Hello ", 0, 0.5),
            piece("big world. ", 0.5, 1.5),
        ])
        XCTAssertEqual(words.map(\.text), ["Hello", "big", "world."])
        XCTAssertEqual(words[0].start, 0)
        XCTAssertEqual(words[0].end, 0.5)
        // "big world." is ten characters over one second: "big" the first three, "world." the last six.
        XCTAssertEqual(words[1].start, 0.5, accuracy: 1e-9)
        XCTAssertEqual(words[1].end, 0.8, accuracy: 1e-9)
        XCTAssertEqual(words[2].start, 0.9, accuracy: 1e-9)
        XCTAssertEqual(words[2].end, 1.5, accuracy: 1e-9)
    }

    func testNothingHeardGivesNoWords() {
        XCTAssertEqual(SpokenWords.merge([]), [])
        XCTAssertEqual(SpokenWords.merge([piece(" ", 0, 0.1), piece("▁", 0.1, 0.2)]), [])
    }
}
