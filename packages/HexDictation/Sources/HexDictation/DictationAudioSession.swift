// Ported from Hex ios/HEXMobile/AudioBackend.swift (SystemAudioManager's capture session and its release), HEXShared/MicrophoneChoice.swift (MicrophoneRoute, Automatic) and HEXShared/AudioSessionControlling.swift.
#if os(iOS)
import AVFAudio
import Foundation
import os

/// Hex's recording session for an app's dictation recorder: call `begin()` right before the
/// recorder starts and `end()` once it stops, once each per recording. Safe from any thread;
/// calls are serialized. A recording can begin before the previous one's `end()` (a recorder
/// lets go only after its last buffer); the session stays active until the last one ends.
///
/// It records in `playAndRecord` with `mixWithOthers` and A2DP output, so another app's video
/// or music keeps playing and AirPods stay in stereo, from Hex's Automatic microphone: a wired
/// or USB headset's, the car's in CarPlay, otherwise the iPhone's (never a Bluetooth
/// hands-free one, so nothing waits for call audio). It sets no preferred sample rate:
/// `playAndRecord` runs the microphone and the output at one rate, and asking for 16 kHz moved
/// everything the iPhone played and recorded (a screen recording's audio too) to 16 kHz while
/// the session was held. The recorder converts to 16 kHz itself. `end()` deactivates with
/// `notifyOthersOnDeactivation`, so other apps' audio comes back.
public enum DictationAudioSession {
    public static func begin() throws {
        try CaptureSession.shared.begin()
    }

    public static func end() {
        CaptureSession.shared.end()
    }
}

/// The `AVAudioSession` calls dictation makes, so tests can check how it records and lets go.
protocol AudioSessionControlling: AnyObject {
    var category: AVAudioSession.Category { get }
    var mode: AVAudioSession.Mode { get }
    var categoryOptions: AVAudioSession.CategoryOptions { get }
    /// The inputs the current category offers.
    var microphones: [Microphone] { get }
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    /// Records from `microphone`, or from iOS's choice for nil.
    func prefer(_ microphone: Microphone?) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    func setAllowHapticsAndSystemSoundsDuringRecording(_ inValue: Bool) throws
}

extension AVAudioSession: AudioSessionControlling {
    var microphones: [Microphone] {
        (availableInputs ?? []).map(Microphone.init)
    }

    func prefer(_ microphone: Microphone?) throws {
        try setPreferredInput(microphone.flatMap { wanted in
            availableInputs?.first { $0.uid == wanted.uid }
        })
    }
}

/// An input iOS offers (`AVAudioSessionPortDescription`), as a value tests can make.
struct Microphone: Equatable, Sendable {
    let uid: String
    let name: String
    let port: AVAudioSession.Port

    init(uid: String, name: String, port: AVAudioSession.Port) {
        self.uid = uid
        self.name = name
        self.port = port
    }

    init(_ description: AVAudioSessionPortDescription) {
        self.init(uid: description.uid, name: description.portName, port: description.portType)
    }
}

/// Which input a dictation records from, and the session it records in.
enum MicrophoneRoute {
    /// Automatic: a wired or USB headset's microphone (close to the mouth, no call audio) and, in
    /// CarPlay, the car's (the one the car has for its driver, which Siri and calls use, where
    /// the iPhone's would hear the car's speakers and the road), otherwise the iPhone's. nil
    /// when none of these is offered.
    static func capture(from inputs: [Microphone]) -> Microphone? {
        for port in [AVAudioSession.Port.headsetMic, .usbAudio, .carAudio, .builtInMic] {
            if let input = inputs.first(where: { $0.port == port }) { return input }
        }
        return nil
    }

    /// `.mixWithOthers` keeps other apps' video and music playing, and A2DP keeps headphones in
    /// stereo while another microphone records.
    static let categoryOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]
    static let mode: AVAudioSession.Mode = .measurement
}

final class CaptureSession: @unchecked Sendable {
    static let shared = CaptureSession(session: AVAudioSession.sharedInstance())

    private static let log = Logger(subsystem: "HexDictation", category: "audio")

    /// Every call goes through it, one at a time.
    private let lock = NSLock()
    private let session: any AudioSessionControlling
    /// Recordings that began and haven't ended. Not in Hex, whose one recorder never overlaps
    /// itself: here a dictation can start while the last one's recorder still waits for its
    /// final buffer, and that late `end()` must not deactivate the new recording's session.
    private var holders = 0

    init(session: any AudioSessionControlling) {
        self.session = session
    }

    /// The category is set only when it changes: on iOS 27 setting it again, even unchanged,
    /// while the app is in the background asks iOS to interrupt others, which it refuses there
    /// ("can't stop others because it is in the background"), and the dictation failed with
    /// "Another app is using audio" (cannotInterruptOthers, Hex TestFlight build 129). The input
    /// is always set, never left to an earlier preference or to iOS, which routes CarPlay first.
    /// (Hex falls back to plain mixing when iOS refuses anyway; this session always mixes, so
    /// there is nothing to fall back to.)
    func begin() throws {
        try lock.withLock {
            if session.category != .playAndRecord || session.mode != MicrophoneRoute.mode
                || session.categoryOptions != MicrophoneRoute.categoryOptions {
                try session.setCategory(.playAndRecord, mode: MicrophoneRoute.mode, options: MicrophoneRoute.categoryOptions)
            }
            try session.setActive(true, options: [])
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try? session.prefer(MicrophoneRoute.capture(from: session.microphones))
            holders += 1
        }
    }

    func end() {
        lock.withLock {
            guard holders > 0 else { return }
            holders -= 1
            guard holders == 0 else { return }
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                Self.log.error("audio_session_deactivation_failed code=\((error as NSError).code, privacy: .public)")
            }
        }
    }
}
#endif
