import Foundation

/// Wakes, unlocks, darkens and locks the Mac through mac-remote-unlock's
/// helper (docs/term-integration.md in that repo). Enrolling keeps the
/// helper's tailnet address in UserDefaults and the token it issued Term in
/// the Keychain behind Face ID; every action reads the token, so asks for Face ID.
@MainActor @Observable
final class MacUnlock {
  static let shared = MacUnlock(defaults: .standard, tokens: .keychain,
                                transport: { try await URLSession.shared.data(for: $0) })

  /// The token, read behind Face ID.
  enum TokenRead: Sendable, Equatable {
    case token(String)
    /// Face ID was cancelled or didn't match.
    case denied
    /// Gone: never stored, or invalidated by a change to Face ID.
    case missing
  }

  /// Where the token lives: the Keychain, or a test's.
  struct TokenStore: Sendable {
    /// Asks for Face ID with `reason`.
    var read: @Sendable (_ reason: String) async -> TokenRead
    /// False when it wasn't stored.
    var save: @Sendable (String) -> Bool
    var delete: @Sendable () -> Void

    static let keychain = TokenStore(
      read: { reason in
        // The Keychain read waits for Face ID: keep it off the main thread and the concurrency pool.
        await withCheckedContinuation { done in
          DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: Keychain.macUnlockToken(reason: reason)) }
        }
      },
      save: { Keychain.setMacUnlockToken($0) },
      delete: { _ = Keychain.setMacUnlockToken(nil) })
  }

  typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  enum Action: String, Sendable {
    case wake, screenOff = "screen-off", lock

    /// What Face ID says it is for.
    var reason: String {
      switch self {
      case .wake: "Unlock your Mac"
      case .screenOff: "Turn off your Mac's display"
      case .lock: "Lock your Mac"
      }
    }
  }

  static let port = 8487
  static let refused = "Term's unlock token was refused; enroll again in Settings"
  static let unreachable = "Couldn't reach the Mac's unlock helper"

  /// The helper, `https://<mac>.<tailnet>.ts.net:8487`; nil until enrolled.
  private(set) var baseURL: URL?
  /// An enrollment or action is waiting on Face ID or the helper.
  private(set) var busy = false
  var isEnrolled: Bool { baseURL != nil }

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let tokens: TokenStore
  @ObservationIgnored private let transport: Transport
  private static let baseURLKey = "macUnlockURL"

  init(defaults: UserDefaults, tokens: TokenStore, transport: @escaping Transport) {
    self.defaults = defaults
    self.tokens = tokens
    self.transport = transport
    baseURL = defaults.string(forKey: Self.baseURLKey).flatMap(URL.init(string:))
  }

  /// The helper's address on the Mac named `mac` (`studio.tailnet.ts.net`).
  static func baseURL(forMac mac: String) -> URL? {
    let host = mac.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !host.isEmpty, !host.contains(where: { $0 == "/" || $0 == ":" || $0 == "@" || $0.isWhitespace }) else { return nil }
    var components = URLComponents()
    components.scheme = "https"
    components.host = host
    components.port = port
    return components.url
  }

  // MARK: Actions

  /// Wakes the display and types the Mac's stored password into its lock
  /// screen. Returns once the helper replies (unlocking takes up to about
  /// ten seconds): nil when it did, otherwise what went wrong, in a sentence.
  func wake() async -> String? { await perform(.wake) }
  func lock() async -> String? { await perform(.lock) }
  func screenOff() async -> String? { await perform(.screenOff) }

  private func perform(_ action: Action) async -> String? {
    guard let baseURL else { return "Enroll Term with the Mac in Settings › Mac Unlock" }
    guard !busy else { return "Still waiting on the Mac" }
    busy = true
    defer { busy = false }
    let started = ProcessInfo.processInfo.systemUptime
    func log(_ fields: String) {
      DiagnosticLog.record(.screen, "mac-unlock", "action=\(action.rawValue) \(fields)"
        + " after=\(DiagnosticLog.seconds(ProcessInfo.processInfo.systemUptime - started))")
    }

    let token: String
    switch await tokens.read(action.reason) {
    case .token(let read): token = read
    case .denied:
      log("result=face-id-denied")
      return "Face ID didn't confirm it's you"
    case .missing:
      log("result=token-missing")
      forget()
      return "Term's unlock token is gone; enroll again in Settings"
    }

    var request = URLRequest(url: baseURL.appending(path: "api/action"), timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONEncoder().encode(["action": action.rawValue])
    guard let (data, status) = await send(request) else {
      log("status=none")
      return Self.unreachable
    }
    switch status {
    case 200:
      let locked = (try? JSONDecoder().decode(StateReply.self, from: data)).map { String($0.locked) } ?? "unknown"
      log("status=200 locked=\(locked)")
      return nil
    case 403:
      log("status=403")
      forget()
      return Self.refused
    default:
      log("status=\(status)")
      return Self.helperError(data) ?? "The Mac's unlock helper answered \(status)"
    }
  }

  // MARK: Enrollment

  /// Registers Term with the helper on `mac` using the one-time `code` that
  /// `mac-remote-unlock enroll` printed, then keeps the token it returns
  /// and the helper's address. Nil when enrolled; otherwise why not, and
  /// nothing is kept.
  func enroll(mac: String, code: String) async -> String? {
    guard let base = Self.baseURL(forMac: mac) else { return "Enter the Mac's tailnet name, like mac.tailnet.ts.net" }
    let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !code.isEmpty else { return "Paste the code from mac-remote-unlock enroll" }
    guard !busy else { return "Still waiting on the Mac" }
    busy = true
    defer { busy = false }
    let started = ProcessInfo.processInfo.systemUptime
    func log(_ fields: String) {
      DiagnosticLog.record(.screen, "mac-unlock-enroll",
                           "\(fields) after=\(DiagnosticLog.seconds(ProcessInfo.processInfo.systemUptime - started))")
    }

    var request = URLRequest(url: base.appending(path: "api/token/register"), timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONEncoder().encode(["code": code, "name": "Term"])
    guard let (data, status) = await send(request) else {
      log("status=none")
      return Self.unreachable
    }
    switch status {
    case 200:
      guard let token = (try? JSONDecoder().decode(TokenReply.self, from: data))?.token, !token.isEmpty else {
        log("status=200 result=no-token")
        return "The Mac's unlock helper sent no token"
      }
      guard tokens.save(token) else {
        log("status=200 result=keychain-refused")
        return "The Keychain didn't keep the token. Try again."
      }
      defaults.set(base.absoluteString, forKey: Self.baseURLKey)
      baseURL = base
      log("status=200 result=enrolled")
      return nil
    case 403:
      log("status=403")
      return "The Mac refused that code; run mac-remote-unlock enroll for a new one"
    default:
      log("status=\(status)")
      return Self.helperError(data) ?? "The Mac's unlock helper answered \(status)"
    }
  }

  /// Deletes the token and the helper's address. The Mac keeps the token's
  /// hash until it is revoked there.
  func forget() {
    tokens.delete()
    defaults.removeObject(forKey: Self.baseURLKey)
    baseURL = nil
    DiagnosticLog.record(.screen, "mac-unlock-forget")
  }

  // MARK: Wire

  private struct StateReply: Decodable { let locked: Bool }
  private struct TokenReply: Decodable { let token: String }
  private struct ErrorReply: Decodable { let error: String }

  /// The reply's body and status; nil when the helper didn't answer.
  private func send(_ request: URLRequest) async -> (Data, Int)? {
    guard let (data, response) = try? await transport(request), let http = response as? HTTPURLResponse else { return nil }
    return (data, http.statusCode)
  }

  private static func helperError(_ data: Data) -> String? {
    guard let reason = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.error, !reason.isEmpty else { return nil }
    return reason
  }
}
