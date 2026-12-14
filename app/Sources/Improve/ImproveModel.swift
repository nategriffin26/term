import Observation
import PhotosUI
import SwiftUI

/// The sheet's state: the note, the extra photos, where sending is, and
/// dictation into the note.
@MainActor @Observable
final class ImproveModel {
  enum Phase: Equatable {
    case editing
    case sending
    case failed(String)
    case sent
  }

  let screenshot: UIImage
  let screen: ImproveScreen
  var note = ""
  private(set) var photos: [Photo] = []
  private(set) var phase = Phase.editing
  @ObservationIgnored private let dictation: Dictation
  /// Posts the request to Dross core on the Mac.
  @ObservationIgnored private let post: @MainActor (ImproveRequest) async throws(ImproveSender.Failure) -> Void
  /// What dictation last had to say (the microphone refused, the key
  /// rejected, why Send sent nothing), shown for 8 seconds as the terminal shows it.
  private(set) var voiceNotice: String?
  @ObservationIgnored private var noticeTimer: Task<Void, Never>?
  /// Settings › Voice over the sheet: there is no OpenRouter key yet, or the strip's failure is fixed there.
  var showsVoiceSettings = false
  /// This sheet as a dictation destination; no other sheet's or terminal's matches it.
  @ObservationIgnored private let dictationID = UUID()
  @ObservationIgnored private var isOpen = true
  /// Speech said into the note is heard or on its way: Send waits for it, so it may go before the note has text.
  private(set) var hasSpeech = false
  /// Send is waiting for speech said into the note, which still types into it.
  @ObservationIgnored private var awaitsSpeech = false
  @ObservationIgnored private var voiceObserver: NSObjectProtocol?

  struct Photo: Identifiable {
    let id = UUID()
    let image: UIImage
  }

  /// `post` sends the request to `host` unless given.
  init(screenshot: UIImage, screen: ImproveScreen, host: String, dictation: Dictation = .shared,
       post: (@MainActor (ImproveRequest) async throws(ImproveSender.Failure) -> Void)? = nil) {
    self.screenshot = screenshot
    self.screen = screen
    self.dictation = dictation
    if let post {
      self.post = post
    } else {
      self.post = { request throws(ImproveSender.Failure) in try await ImproveSender.send(request, to: host) }
    }
    voiceObserver = NotificationCenter.default.addObserver(forName: .voiceStateChanged, object: dictation, queue: nil) {
      [weak self] _ in MainActor.assumeIsolated { self?.voiceChanged() }
    }
  }

  isolated deinit { voiceObserver.map(NotificationCenter.default.removeObserver) }

  var canSend: Bool {
    phase != .sending && phase != .sent && (hasSpeech || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  func add(_ items: [PhotosPickerItem]) async {
    for item in items {
      guard let data = try? await item.loadTransferable(type: Data.self),
            let image = await UIImage(data: data)?.byPreparingThumbnail(ofSize: Self.photoBox)
      else { continue }
      photos.append(Photo(image: image))
    }
  }

  func remove(_ photo: Photo) {
    photos.removeAll { $0.id == photo.id }
  }

  /// Sends the note once speech said into it, heard or on its way, has
  /// typed into it. With none to type, or a failure holding it back,
  /// nothing is sent, the note stays and the notice says why.
  func send() async {
    guard canSend else { return }
    phase = .sending
    awaitsSpeech = true
    let typed = await withCheckedContinuation { continuation in
      if !dictation.finish(self, then: { continuation.resume(returning: $0) }) { continuation.resume(returning: true) }
    }
    awaitsSpeech = false
    let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    guard typed, !note.isEmpty else {
      phase = .editing
      return
    }
    let screenshot = screenshot
    let photos = photos.map(\.image)
    let jpegs = await Task.detached {
      (ImproveCapture.jpeg(screenshot, maxSide: 3000), photos.compactMap { ImproveCapture.jpeg($0, maxSide: 1600) })
    }.value
    guard let shot = jpegs.0 else {
      phase = .failed("Couldn't encode the screenshot")
      return
    }
    let request = ImproveRequest(
      screen: screen, build: ImproveBuild.id, note: note, screenshot: shot.base64EncodedString(),
      photos: jpegs.1.isEmpty ? nil : jpegs.1.map { $0.base64EncodedString() })
    do throws(ImproveSender.Failure) {
      try await post(request)
      DiagnosticLog.record(.improve, "sent", "photos=\(photos.count)")
      phase = .sent
    } catch {
      DiagnosticLog.record(.improve, "failed", "kind=\(error.kind)")
      phase = .failed(error.message)
    }
  }

  private func voiceChanged() {
    let speaking = dictation.hasSpeech(for: self)
    if speaking != hasSpeech { hasSpeech = speaking }
  }

  /// Photos are kept at a size a phone screen shows sharply, not at the camera's.
  private static let photoBox = CGSize(width: 1600, height: 1600)
}

extension ImproveModel: DictationTarget {
  /// This sheet while it is open: text said into it types here, held while
  /// the note is being sent (it types if sending fails) but not while Send
  /// waits for it; once the sheet is gone, or the note sent, text still on
  /// its way goes to the clipboard.
  var dictationDestination: DictationDestination? {
    guard isOpen, phase != .sent else { return nil }
    return DictationDestination(host: dictationID, tmuxSession: nil, connection: self,
                                acceptsInput: phase != .sending || awaitsSpeech)
  }

  /// Added at the end of the note, a space first when it continues a word.
  func typeDictation(_ text: String) {
    guard !text.isEmpty else { return }
    note += DictatedText.typed(text, continuing: note.last.map { !$0.isWhitespace } ?? false)
  }

  /// A note takes on-device dictation's lists and paragraphs as said.
  var dictationKeepsLineBreaks: Bool { true }

  func dictationNotice(_ text: String) {
    voiceNotice = text
    noticeTimer?.cancel()
    noticeTimer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(8))
      guard !Task.isCancelled else { return }
      self?.voiceNotice = nil
    }
  }

  func dictationNeedsSettings() {
    showsVoiceSettings = true
  }

  /// The sheet is gone: listening into it stops.
  func closed() {
    isOpen = false
    dictation.targetLostFocus(self)
  }
}
