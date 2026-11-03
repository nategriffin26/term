import Foundation

/// Sends a request to Dross core through the SSH connection Term has to the
/// Mac: the body goes up over SFTP (so the screenshot never sits in a command
/// line; term_exec has no stdin) and `curl` posts it from the Mac to core,
/// which listens only on that machine.
enum ImproveSender {
  enum Failure: Error, Equatable {
    case noHost(String)
    case hostKeyNotPinned(String)
    case host(String)
    case coreDown
    case timedOut
    case rejected(String)
    case unexpected(String)

    /// A few words for the sheet.
    var message: String {
      switch self {
      case .noHost(let alias): "No host named \(alias)"
      case .hostKeyNotPinned(let alias): "Connect to \(alias) once first"
      case .host(let why): why
      case .coreDown: "Dross isn't running"
      case .timedOut: "Dross didn't answer"
      case .rejected(let why): why
      case .unexpected(let what): what
      }
    }

    /// The kind alone, for the diagnostic log: the text can carry the host's output.
    var kind: String {
      switch self {
      case .noHost: "no-host"
      case .hostKeyNotPinned: "host-key"
      case .host: "host"
      case .coreDown: "core-down"
      case .timedOut: "timeout"
      case .rejected: "rejected"
      case .unexpected: "unexpected"
      }
    }
  }

  private static let directory = ".config/term/improve"

  static let prepareCommand = #"umask 077; mkdir -p "$HOME/\#(directory)" 2>&1"#

  /// Posts the file and removes it, whatever curl says. The status line follows the body so a
  /// 400's `{ error }` still reaches the phone.
  static func postCommand(file: String) -> String {
    #"f="$HOME/\#(directory)/\#(file)"; curl -sS --max-time 30 -X POST -H 'content-type: application/json' "#
      + #"--data-binary @"$f" -w '\n%{http_code}' \#(ImproveConfig.endpoint) 2>&1; s=$?; rm -f "$f"; exit $s"#
  }

  @MainActor
  static func send(_ request: ImproveRequest, to alias: String) async throws(Failure) {
    guard let host = ConfigStore.shared.host(alias: alias) else { throw .noHost(alias) }
    let spec = Tab.spec(for: host)
    guard spec.hostKey != nil else { throw .hostKeyNotPinned(alias) }
    guard let body = try? JSONEncoder().encode(request) else { throw .unexpected("Couldn't encode the request") }
    try await send(body, via: RemoteFS(spec: spec))
  }

  static func send(_ body: Data, via fs: RemoteFS) async throws(Failure) {
    let file = UUID().uuidString + ".json"
    let local = URL.temporaryDirectory.appending(path: "improve-" + file)
    defer { try? FileManager.default.removeItem(at: local) }
    let out: (status: Int32, stdout: Data)
    do {
      try body.write(to: local, options: [.atomic, .completeFileProtection])
      let prepared = try await fs.exec(prepareCommand)
      guard prepared.status == 0 else { throw RemoteFSError.failed("Couldn't write on the Mac") }
      try await fs.upload(local, to: "~/\(directory)/\(file)", ifMtime: nil) { _ in }
      out = try await fs.exec(postCommand(file: file))
    } catch let error as RemoteFSError {
      throw .host(error.message)
    } catch {
      throw .host(error.localizedDescription)
    }
    try check(status: out.status, output: String(decoding: out.stdout, as: UTF8.self))
  }

  /// curl's exit status and its output (body, newline, HTTP status) as a result.
  static func check(status: Int32, output: String) throws(Failure) {
    switch status {
    case 0: break
    case 7: throw .coreDown
    case 28: throw .timedOut
    default: throw .unexpected("curl failed (\(status))")
    }
    let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
    guard let code = lines.last.flatMap({ Int($0) }) else { throw .unexpected("Dross sent no status") }
    guard code != 200 else { return }
    let body = lines.dropLast().joined(separator: "\n")
    if let data = body.data(using: .utf8),
       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let error = object["error"] as? String, !error.isEmpty {
      throw .rejected(error)
    }
    throw .rejected("Dross answered \(code)")
  }
}
