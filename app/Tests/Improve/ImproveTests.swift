import XCTest
@testable import Term

final class ImproveRequestTests: XCTestCase {
  private func json(_ request: ImproveRequest) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
  }

  /// The body core's `Improve.Request` validates: exactly these fields, names and types.
  func testBodyMatchesTheContract() throws {
    let request = ImproveRequest(
      screen: ImproveScreen(name: "terminal", params: ["tab": "2", "host": "mac"]),
      build: "0.1 (1) abc1234 2026-11-03T10:00:00Z", note: "Bigger tabs", screenshot: "c2hvdA==", photos: ["cGhvdG8="])
    let body = try json(request)
    XCTAssertEqual(Set(body.keys), ["app", "screen", "build", "note", "screenshot", "photos"])
    XCTAssertEqual(body["app"] as? String, "term")
    XCTAssertEqual(body["build"] as? String, "0.1 (1) abc1234 2026-11-03T10:00:00Z")
    XCTAssertEqual(body["note"] as? String, "Bigger tabs")
    XCTAssertEqual(body["screenshot"] as? String, "c2hvdA==")
    XCTAssertEqual(body["photos"] as? [String], ["cGhvdG8="])
    let screen = try XCTUnwrap(body["screen"] as? [String: Any])
    XCTAssertEqual(screen["name"] as? String, "terminal")
    XCTAssertEqual(screen["params"] as? [String: String], ["tab": "2", "host": "mac"])
  }

  /// `photos` is optional in the contract: no photos means no field, and a screen with no params still sends `params`.
  func testNoPhotosOmitsTheField() throws {
    let body = try json(ImproveRequest(screen: ImproveScreen(name: "menu.tmux"), build: "b", note: "n", screenshot: "s"))
    XCTAssertNil(body["photos"])
    let screen = try XCTUnwrap(body["screen"] as? [String: Any])
    XCTAssertEqual((screen["params"] as? [String: Any])?.count, 0)
  }

  func testBuildIdPinsVersionCommitAndTime() {
    let info: [String: Any] = ["CFBundleShortVersionString": "0.1", "CFBundleVersion": "7",
                               "TermBuildCommit": "36b4575-dirty", "TermBuildTime": "2026-11-03T10:00:00Z"]
    XCTAssertEqual(ImproveBuild.id(from: info), "0.1 (7) 36b4575-dirty 2026-11-03T10:00:00Z")
    XCTAssertEqual(ImproveBuild.id(from: [:]), "? (?) unknown unknown")
  }

  /// The capture's JPEG decodes as an image and respects the size limit.
  func testJPEGDecodesAndIsLimited() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 1000), format: format).image { c in
      UIColor.red.setFill()
      c.fill(CGRect(x: 0, y: 0, width: 400, height: 1000))
    }
    let small = try XCTUnwrap(UIImage(data: XCTUnwrap(ImproveCapture.jpeg(image, maxSide: 500))))
    XCTAssertEqual(max(small.size.width, small.size.height) * small.scale, 500)
    let whole = try XCTUnwrap(UIImage(data: XCTUnwrap(ImproveCapture.jpeg(image, maxSide: 3000))))
    XCTAssertEqual(whole.size.height * whole.scale, 1000)
  }
}

final class ImproveSenderTests: XCTestCase {
  private func failure(status: Int32 = 0, _ output: String) -> ImproveSender.Failure? {
    do { try ImproveSender.check(status: status, output: output); return nil } catch { return error }
  }

  func testOKPasses() {
    XCTAssertNil(failure("{\"id\":\"a\",\"status\":\"queued\"}\n200"))
  }

  /// A 400 names the bad field in `{ error }`; the sheet shows exactly that.
  func testBadRequestShowsCoresError() {
    XCTAssertEqual(failure("{\"error\":\"screenshot is not an image\"}\n400"), .rejected("screenshot is not an image"))
  }

  /// Before core is live, a 404 is not JSON.
  func testNotFoundWithoutJSON() {
    XCTAssertEqual(failure("Not Found\n404"), .rejected("Dross answered 404"))
    XCTAssertEqual(failure("\n500"), .rejected("Dross answered 500"))
  }

  func testCurlExitStatuses() {
    XCTAssertEqual(failure(status: 7, "curl: (7) Failed to connect to 127.0.0.1 port 8820"), .coreDown)
    XCTAssertEqual(failure(status: 28, "curl: (28) Operation timed out"), .timedOut)
    XCTAssertEqual(failure(status: 6, "curl: (6) Could not resolve host"), .unexpected("curl failed (6)"))
  }

  func testMissingStatusLine() {
    XCTAssertEqual(failure(""), .unexpected("Dross sent no status"))
    XCTAssertEqual(failure("{}"), .unexpected("Dross sent no status"))
  }

  /// The body is a file on the Mac, never part of the command, and the file is removed whatever curl says.
  func testCommandReadsTheFileAndRemovesIt() {
    let command = ImproveSender.postCommand(file: "x.json")
    XCTAssertTrue(command.contains(#"--data-binary @"$f""#))
    XCTAssertTrue(command.contains(#"rm -f "$f"; exit $s"#))
    XCTAssertTrue(command.contains("http://127.0.0.1:8820/improve"))
  }
}

@MainActor
final class ImproveIdentityTests: XCTestCase {
  private func window() -> (UIWindow, SpaceController) {
    let space = SpaceController(sceneID: UUID().uuidString)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.rootViewController = TerminalNavigationController(rootViewController: space)
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    return (window, space)
  }

  func testTerminalNamesItsTab() {
    let (window, _) = window()
    let screen = ImproveIdentity.screen(in: window)
    XCTAssertEqual(screen.name, "terminal")
    XCTAssertEqual(screen.params["tab"], "1")
  }

  func testMenuTabsAndSettingsPages() {
    let (window, space) = window()
    space.menu.isOpen = true
    for (tab, name) in [(MenuTab.sessions, "menu.sessions"), (.tmux, "menu.tmux"), (.files, "menu.files"),
                        (.screen, "menu.screen"), (.settings, "menu.settings")] {
      space.menu.tab = tab
      XCTAssertEqual(ImproveIdentity.screen(in: window).name, name)
    }
    space.menu.settingsPath = [.appearance, .themes]
    XCTAssertEqual(ImproveIdentity.screen(in: window).name, "menu.settings.themes")
    space.menu.settingsPath = []
    XCTAssertEqual(ImproveIdentity.screen(in: window).name, "menu.settings")
  }
}
