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
  @ObservationIgnored private let host: String
  /// What dictation last had to say (the microphone refused, the key
  /// rejected), shown for 8 seconds as the terminal shows it.
  private(set) var voiceNotice: String?
  @ObservationIgnored private var noticeTimer: Task<Void, Never>?
  /// Settings › Voice over the sheet: there is no OpenRouter key yet, or the strip's failure is fixed there.
  var showsVoiceSettings = false
  /// This sheet as a dictation destination; no other sheet's or terminal's matches it.
  @ObservationIgnored private let dictationID = UUID()
  @ObservationIgnored private var isOpen = true

  struct Photo: Identifiable {
    let id = UUID()
    let image: UIImage
  }

  init(screenshot: UIImage, screen: ImproveScreen, host: String) {
    self.screenshot = screenshot
    self.screen = screen
    self.host = host
  }

  var canSend: Bool {
    phase != .sending && phase != .sent && !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

  func send() async {
    guard canSend else { return }
    phase = .sending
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
      screen: screen, build: ImproveBuild.id,
      note: note.trimmingCharacters(in: .whitespacesAndNewlines),
      screenshot: shot.base64EncodedString(),
      photos: jpegs.1.isEmpty ? nil : jpegs.1.map { $0.base64EncodedString() })
    do throws(ImproveSender.Failure) {
      try await ImproveSender.send(request, to: host)
      DiagnosticLog.record(.improve, "sent", "photos=\(photos.count)")
      phase = .sent
    } catch {
      DiagnosticLog.record(.improve, "failed", "kind=\(error.kind)")
      phase = .failed(error.message)
    }
  }

  /// Photos are kept at a size a phone screen shows sharply, not at the camera's.
  private static let photoBox = CGSize(width: 1600, height: 1600)
}

extension ImproveModel: DictationTarget {
  /// This sheet while it is open: text said into it types here, held while
  /// the note is being sent (it types if sending fails); once the sheet is
  /// gone, or the note sent, text still on its way goes to the clipboard.
  var dictationDestination: DictationDestination? {
    guard isOpen, phase != .sent else { return nil }
    return DictationDestination(host: dictationID, tmuxSession: nil, connection: self, acceptsInput: phase != .sending)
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
    Dictation.shared.targetLostFocus(self)
  }
}
