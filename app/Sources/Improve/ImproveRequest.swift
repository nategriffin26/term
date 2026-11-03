import Foundation

/// Improve, the sheet that sends a note about the screen he is on to Dross
/// core, which starts a worker for it. This file is the wire contract
/// (`Improve.Request` in Dross core's contract.ts) and what names this build.

/// The screen as core wants it named: a view name and the few params that identify it.
struct ImproveScreen: Encodable, Equatable, Sendable {
  var name: String
  var params: [String: String] = [:]
}

/// A POST /improve body. Images are base64 JPEG.
struct ImproveRequest: Encodable, Sendable {
  let app = "term"
  var screen: ImproveScreen
  var build: String
  var note: String
  var screenshot: String
  var photos: [String]?
}

/// What this build sets in app/Config (Signing.xcconfig, Info.plist `TermImproveHost`).
enum ImproveConfig {
  /// Alias of the saved host that is the Mac running Dross core; nil turns Improve off.
  static let hostAlias: String? = {
    let alias = (Bundle.main.object(forInfoDictionaryKey: "TermImproveHost") as? String)?
      .trimmingCharacters(in: .whitespaces)
    return alias.flatMap { $0.isEmpty ? nil : $0 }
  }()

  /// Reached from the Mac itself, over the SSH connection Term already has to it.
  static let endpoint = "http://127.0.0.1:8820/improve"
}

/// Pins the exact build: version, the commit it was built from, and when.
enum ImproveBuild {
  static let id = id(from: Bundle.main.infoDictionary ?? [:])

  static func id(from info: [String: Any]) -> String {
    let short = info["CFBundleShortVersionString"] as? String ?? "?"
    let build = info["CFBundleVersion"] as? String ?? "?"
    let commit = info["TermBuildCommit"] as? String ?? "unknown"
    let time = info["TermBuildTime"] as? String ?? "unknown"
    return "\(short) (\(build)) \(commit) \(time)"
  }
}
