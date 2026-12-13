// Ported from Hex ios/HEXMobileTests/DictationControllerTests.swift (testTheKeyboardsSpeechModelDownloadsByItselfOnlyWhereTheKeyboardWouldUseIt, the parts about the connection and space).
@testable import HexDictation
import XCTest

final class DownloadRuleTests: XCTestCase {
    /// Parakeet downloads by itself only on Wi-Fi or wired with 2 GB free; allowing mobile
    /// data waives the connection and nothing else.
    func testParakeetDownloadsOnWiFiWithRoomUnlessMobileDataIsAllowed() {
        func hold(unmetered: Bool? = true, free: Int64? = 8_000_000_000, cellular: Bool = false) -> DownloadWait? {
            ParakeetDownload.hold(unmetered: unmetered, freeBytes: free, allowsCellular: cellular)
        }
        XCTAssertNil(hold(), "on Wi-Fi with room")
        XCTAssertEqual(hold(unmetered: false), .wifi, "cellular, a hotspot or Low Data Mode")
        XCTAssertEqual(hold(unmetered: nil), .wifi, "before the connection is known")
        XCTAssertEqual(hold(free: 1_500_000_000), .space)
        XCTAssertEqual(hold(free: 1_999_999_999), .space)
        XCTAssertNil(hold(free: 2_000_000_000))
        XCTAssertNil(hold(free: nil), "space the system doesn't report doesn't hold it")
        // Use mobile data: any connection, nothing else waived.
        XCTAssertNil(hold(unmetered: false, cellular: true), "mobile data allowed starts it on cellular")
        XCTAssertNil(hold(unmetered: nil, cellular: true))
        XCTAssertEqual(hold(unmetered: false, free: 1_500_000_000, cellular: true), .space)
    }
}
