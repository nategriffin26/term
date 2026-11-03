import Observation
import PhotosUI
import SwiftUI

/// The sheet's state: the note, the extra photos, and where sending is.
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
