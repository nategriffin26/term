import XCTest
@testable import Term

/// MacUnlock against a fake mac-remote-unlock helper and a fake Keychain:
/// what it sends, what it keeps, and the sentence it returns. No Face ID,
/// no network.
@MainActor
final class MacUnlockTests: XCTestCase {
  /// The helper: keeps every request and answers each with `reply`'s status and body.
  final class FakeHelper: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [URLRequest] = []
    private let reply: @Sendable (URLRequest) throws -> (Int, String)

    init(reply: @escaping @Sendable (URLRequest) throws -> (Int, String)) { self.reply = reply }

    var requests: [URLRequest] { lock.withLock { received } }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
      lock.withLock { received.append(request) }
      let (status, body) = try reply(request)
      return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
  }

  /// The Keychain item: what is stored, and each Face ID reason asked with.
  final class FakeTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var asked: [String] = []

    var token: String? { lock.withLock { stored } }
    var reasons: [String] { lock.withLock { asked } }

    var store: MacUnlock.TokenStore {
      MacUnlock.TokenStore(
        read: { [self] reason in
          lock.withLock { () -> MacUnlock.TokenRead in
            asked.append(reason)
            guard let stored else { return .missing }
            return .token(stored)
          }
        },
        save: { [self] token in
          lock.withLock { stored = token }
          return true
        },
        delete: { [self] in lock.withLock { stored = nil } })
    }
  }

  private var defaults: UserDefaults!
  private var suite = ""
  private let tokens = FakeTokens()

  override func setUp() {
    suite = "MacUnlockTests-" + UUID().uuidString
    defaults = UserDefaults(suiteName: suite)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
  }

  private func makeUnlock(_ helper: FakeHelper) -> MacUnlock {
    MacUnlock(defaults: defaults, tokens: tokens.store, transport: { try helper.answer($0) })
  }

  /// A helper that issues "tok-1" for any code and answers actions with `action`.
  private func enrollingHelper(action: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> FakeHelper {
    FakeHelper { request in
      if request.url?.path == "/api/token/register" { return (200, #"{"token":"tok-1"}"#) }
      return try action(request)
    }
  }

  /// Enrolled with `mac.tail.ts.net` through the helper.
  private func enrolled(_ helper: FakeHelper) async throws -> MacUnlock {
    let unlock = makeUnlock(helper)
    let failure = await unlock.enroll(mac: "mac.tail.ts.net", code: "123456")
    XCTAssertNil(failure)
    XCTAssertTrue(unlock.isEnrolled)
    return unlock
  }

  private func body(_ request: URLRequest) throws -> [String: String]? {
    try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
  }

  // MARK: Actions

  // Bug: Wake posting without the bearer token, to the wrong path, or with
  // a body the helper can't read: the helper answers 403 or 400 and the
  // Mac stays locked.
  func testWakePostsTheBearerTokenAndTheWakeAction() async throws {
    let helper = enrollingHelper { _ in (200, #"{"locked":false,"displayAsleep":false}"#) }
    let unlock = try await enrolled(helper)

    let failure = await unlock.wake()

    XCTAssertNil(failure)
    let request = try XCTUnwrap(helper.requests.last)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.absoluteString, "https://mac.tail.ts.net:8487/api/action")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    XCTAssertEqual(try body(request), ["action": "wake"])
    XCTAssertEqual(request.timeoutInterval, 20, "unlocking takes up to about ten seconds")
    XCTAssertEqual(tokens.reasons, ["Unlock your Mac"], "Face ID asked once, saying why")
    XCTAssertFalse(unlock.busy)
  }

  // Bug: a refused token showing a generic failure, or leaving Term
  // enrolled with a dead token so every Unlock asks for Face ID and fails
  // again, or leaving the button spinning.
  func testRefusedTokenAsksToEnrollAgainAndForgetsIt() async throws {
    let helper = enrollingHelper { _ in (403, #"{"error":"unknown token"}"#) }
    let unlock = try await enrolled(helper)

    let failure = await unlock.lock()

    XCTAssertEqual(failure, "Term's unlock token was refused; enroll again in Settings")
    XCTAssertEqual(try body(XCTUnwrap(helper.requests.last)), ["action": "lock"])
    XCTAssertFalse(unlock.busy)
    XCTAssertFalse(unlock.isEnrolled)
    XCTAssertNil(tokens.token, "the token is deleted")
    XCTAssertFalse(makeUnlock(helper).isEnrolled, "nor enrolled after a relaunch")
  }

  // Bug: a failed action showing a stock sentence instead of the helper's
  // reason (no stored password, no Accessibility), which says what to fix
  // on the Mac; or a failure the token isn't to blame for forgetting it.
  func testFailedActionShowsTheHelpersReason() async throws {
    let helper = enrollingHelper { _ in (400, #"{"error":"no stored password"}"#) }
    let unlock = try await enrolled(helper)

    let failure = await unlock.wake()

    XCTAssertEqual(failure, "no stored password")
    XCTAssertTrue(unlock.isEnrolled)
    XCTAssertEqual(tokens.token, "tok-1")
  }

  // Bug: the tailnet down or the helper not running ending in silence, or
  // forgetting the token as if it had been refused.
  func testUnreachableHelperSaysSoAndKeepsTheEnrollment() async throws {
    let helper = enrollingHelper { _ in throw URLError(.timedOut) }
    let unlock = try await enrolled(helper)

    let failure = await unlock.screenOff()

    XCTAssertEqual(failure, "Couldn't reach the Mac's unlock helper")
    XCTAssertEqual(try body(XCTUnwrap(helper.requests.last)), ["action": "screen-off"])
    XCTAssertTrue(unlock.isEnrolled)
    XCTAssertEqual(tokens.token, "tok-1")
    XCTAssertFalse(unlock.busy)
  }

  // MARK: Enrollment

  // Bug: register keeping nothing, the wrong token, or not the helper's
  // address: Unlock never appears, or posts somewhere else or without its token.
  func testEnrollKeepsTheReturnedTokenAndTheHelpersAddress() async throws {
    let helper = FakeHelper { _ in (200, #"{"token":"tok-9"}"#) }
    let unlock = makeUnlock(helper)

    let failure = await unlock.enroll(mac: " studio.tailnet.ts.net ", code: " 123456\n")

    XCTAssertNil(failure)
    let request = try XCTUnwrap(helper.requests.last)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.absoluteString, "https://studio.tailnet.ts.net:8487/api/token/register")
    XCTAssertEqual(try body(request), ["code": "123456", "name": "Term"])
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    XCTAssertEqual(tokens.token, "tok-9")
    XCTAssertEqual(unlock.baseURL?.absoluteString, "https://studio.tailnet.ts.net:8487")
    XCTAssertFalse(unlock.busy)
    XCTAssertEqual(makeUnlock(helper).baseURL, unlock.baseURL, "still enrolled after a relaunch")
  }

  // Bug: a wrong or expired code leaving Term half-enrolled: an address
  // with no token, so Unlock shows and can only fail.
  func testRefusedCodeKeepsNothing() async throws {
    let helper = FakeHelper { _ in (403, #"{"error":"wrong code"}"#) }
    let unlock = makeUnlock(helper)

    let failure = await unlock.enroll(mac: "mac.tail.ts.net", code: "999999")

    XCTAssertEqual(failure, "The Mac refused that code; run mac-remote-unlock enroll for a new one")
    XCTAssertFalse(unlock.isEnrolled)
    XCTAssertNil(tokens.token)
    XCTAssertFalse(makeUnlock(helper).isEnrolled)
  }
}
