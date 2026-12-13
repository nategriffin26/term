import Foundation

/// Each recording's speech while it waits for its text, one file each in
/// Caches, so queued speech takes no memory and outlives the app: a part
/// sent through OpenRouter as m4a, a recording dictated on this iPhone as
/// its samples as recorded (16 kHz mono Float32, `pcm`). A file's name is
/// the launch that said it, then the part's place in that launch's order,
/// so names sort in spoken order across launches.
struct SpeechSpool: Sendable {
  /// The extension of an on-device recording's samples.
  static let samples = "pcm"

  let directory: URL
  /// This launch, as nanoseconds since 1970 (19 digits).
  private let launch: String

  init(directory: URL) {
    self.directory = directory
    launch = String(format: "%019llu", clock_gettime_nsec_np(CLOCK_REALTIME))
  }

  /// Writes part `id`'s audio (m4a unless `type` says otherwise); returns its file.
  func write(_ audio: Data, id: Int, type: String = "m4a") throws -> URL {
    let url = directory.appending(path: "\(launch)-\(String(format: "%09d", id)).\(type)")
    try audio.write(to: url, options: .withoutOverwriting)
    return url
  }

  /// Writes an on-device recording's samples as part `id`; returns its file.
  func write(samples: [Float], id: Int) throws -> URL {
    try write(samples.withUnsafeBufferPointer { Data(buffer: $0) }, id: id, type: Self.samples)
  }

  /// An on-device recording's samples, as `write(samples:id:)` left them.
  static func samples(at url: URL) throws -> [Float] {
    try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
  }

  func remove(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
  }

  /// Files earlier launches left, in spoken order.
  func leftovers() -> [URL] {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return files
      .filter { ["m4a", Self.samples].contains($0.pathExtension) && !$0.lastPathComponent.hasPrefix(launch) }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
}
