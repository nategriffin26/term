import Foundation
import HexDictation

/// Hex's speech model on this iPhone: downloaded and loaded in the
/// background while Settings › Voice has dictation here, let go when it has
/// OpenRouter. A dictation never waits for it: Apple Speech takes one until
/// Parakeet is ready.
@MainActor
enum OnDeviceEngine {
  private static var prepared = false

  /// At launch: follows Settings › Voice from then on, and sends recordings
  /// held by a failure again as soon as the speech model is ready.
  static func follow() {
    HexModels.dropCopiesOfAMovedContainer()
    apply()
    NotificationCenter.default.addObserver(forName: .termSettingsChanged, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { apply() }
    }
    Task {
      var ready = false
      for await status in HexDictation.statusUpdates() {
        if status.speechModel == .ready, !ready { Dictation.shared.engineReady() }
        ready = status.speechModel == .ready
      }
    }
  }

  /// Settings › Voice's Use Mobile Data: a download waiting for Wi-Fi starts now, until Term quits.
  static func useMobileData() {
    HexModels.allowsCellular = true
    HexDictation.prepare(engine: .parakeetV2)
  }

  /// Settings › Voice's Try Again, after the speech model failed.
  static func retry() {
    HexDictation.prepare(engine: .parakeetV2)
  }

  private static func apply() {
    switch AppSettings.shared.voiceEngine {
    case .onDevice:
      guard !prepared else { return }
      prepared = true
      HexDictation.prepare(engine: .parakeetV2)
    case .openRouter:
      guard prepared else { return }
      prepared = false
      Task { await HexDictation.unload() }
    }
  }
}
