// Ported from Hex ios/HEXMobileTests/DictationControllerTests.swift (testRecordingMixesWithOtherAppsAudioWhateverTheMicrophone, testEachChoiceRecordsFromItsMicrophoneForTheRoute, testTheSessionPrefersTheChosenInputAndTheKeepaliveTheIPhones, their FakeAudioSession), for the Automatic microphone.
#if os(iOS)
import AVFAudio
@testable import HexDictation
import XCTest

final class AudioSessionTests: XCTestCase {
    func testRecordingMixesWithOtherAppsAudio() throws {
        let session = FakeAudioSession()
        try CaptureSession(session: session).begin()

        guard case .category(let category, let mode, let options)? = session.calls.first else {
            return XCTFail("the category is set first")
        }
        XCTAssertEqual(category, .playAndRecord)
        XCTAssertEqual(mode, .measurement)
        XCTAssertTrue(options.contains(.mixWithOthers), "never interrupts another app's video or music")
        XCTAssertFalse(options.contains(.duckOthers))
        XCTAssertTrue(options.contains(.allowBluetoothA2DP), "headphones stay in stereo")
        XCTAssertFalse(options.contains(.allowBluetoothHFP), "never Bluetooth call audio")
        XCTAssertEqual(session.calls[1], .active(true, []))
    }

    /// In CarPlay, Automatic records from the car's microphone, not the iPhone in its cupholder
    /// hearing the speakers. AirPods keep the iPhone's microphone (music stays at full quality,
    /// nothing waits for call audio).
    func testAutomaticRecordsFromTheRightMicrophoneForTheRoute() throws {
        let routes: [(String, [Microphone], AVAudioSession.Port)] = [
            ("nothing connected", [iPhoneMic], .builtInMic),
            ("CarPlay", [iPhoneMic, carPlay], .carAudio),
            ("AirPods", [iPhoneMic, airPods], .builtInMic),
            ("a Bluetooth car kit", [iPhoneMic, bluetoothCar], .builtInMic),
            ("a wired headset", [iPhoneMic, wiredHeadset], .headsetMic),
        ]
        for (route, connected, port) in routes {
            let session = FakeAudioSession()
            session.connected = connected
            try CaptureSession(session: session).begin()
            XCTAssertEqual(session.calls.last, .preferredInput(port), route)
        }
    }

    /// On iOS 27 setting the category again, even unchanged, from the background asks iOS to
    /// interrupt others, which it refuses (Hex TestFlight build 129).
    func testBackToBackDictationsLeaveTheCategoryAlone() throws {
        let session = FakeAudioSession()
        let capture = CaptureSession(session: session)
        try capture.begin()
        capture.end()
        try capture.begin()
        XCTAssertEqual(session.calls.filter { if case .category = $0 { true } else { false } }.count, 1)
    }

    func testEndingLetsOtherAppsAudioResume() throws {
        let session = FakeAudioSession()
        let capture = CaptureSession(session: session)
        try capture.begin()
        capture.end()
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))

        session.deactivationError = NSError(domain: NSOSStatusErrorDomain, code: 560_030_580)
        try capture.begin()
        capture.end()
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation), "a refused deactivation doesn't throw")
    }

    /// A dictation can begin while the last one's recorder still waits for its final buffer;
    /// that recorder's late end leaves the new recording's session active.
    func testALateEndKeepsTheNextRecordingsSession() throws {
        let session = FakeAudioSession()
        let capture = CaptureSession(session: session)
        try capture.begin()
        try capture.begin()
        capture.end()
        XCTAssertFalse(session.calls.contains(.active(false, .notifyOthersOnDeactivation)), "the second recording still holds it")

        capture.end()
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
    }
}

private final class FakeAudioSession: AudioSessionControlling {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case preferredInput(AVAudioSession.Port?)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    var calls: [Call] = []
    var deactivationError: Error?
    private(set) var category = AVAudioSession.Category.soloAmbient
    private(set) var mode = AVAudioSession.Mode.default
    private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
    /// What iOS offers: Bluetooth hands-free inputs only in a category that allows them.
    var connected: [Microphone] = []

    var microphones: [Microphone] {
        connected.filter {
            categoryOptions.contains(.allowBluetoothHFP) || ($0.port != .bluetoothHFP && $0.port != .bluetoothLE)
        }
    }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        calls.append(.category(category, mode, options))
        self.category = category
        self.mode = mode
        categoryOptions = options
    }

    func prefer(_ microphone: Microphone?) throws {
        calls.append(.preferredInput(microphone?.port))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        calls.append(.active(active, options))
        if !active, let deactivationError { throw deactivationError }
    }

    func setAllowHapticsAndSystemSoundsDuringRecording(_ inValue: Bool) throws {}
}

private let iPhoneMic = Microphone(uid: "Built-In Microphone", name: "iPhone Microphone", port: .builtInMic)
private let airPods = Microphone(uid: "A0:B1:C2:D3:E4:F5-tsco", name: "AirPods Pro", port: .bluetoothHFP)
private let bluetoothCar = Microphone(uid: "10:20:30:40:50:60-tsco", name: "My Car", port: .bluetoothHFP)
private let carPlay = Microphone(uid: "CarPlay-mic", name: "CarPlay", port: .carAudio)
private let wiredHeadset = Microphone(uid: "Wired Headset Microphone", name: "Headset Microphone", port: .headsetMic)
#endif
