import SwiftUI
import XCTest
@testable import Term

/// Opening the menu on Files shows a Files pane, however SwiftUI times its update.
@MainActor
final class FilesTabOpeningTests: XCTestCase {
  private var window: UIWindow?
  private var spaces: [SpaceController] = []

  override func tearDown() async throws {
    SessionRegistry.shared.discardScenes(Set(spaces.map(\.sceneID)))
    window?.isHidden = true
    window = nil
    spaces = []
  }

  // Bug: SwiftUI can update the panel inside isOpen's willSet (a pending ScrollView
  // commit flushes it there). The Files tab's body then read the menu as closed,
  // made no pane and was not run again: Files sat empty, with no list, spinner or error.
  func testFilesShowsAPaneWhenThePanelUpdatesAsItOpens() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    self.window = window
    window.makeKeyAndVisible()
    // Whether the stand-in flush below lands before or after SwiftUI's own handler
    // varies from window to window; ten windows make the old failure all but certain.
    for attempt in 1...10 {
      let space = SpaceController(sceneID: "files-opening-" + UUID().uuidString)
      spaces.append(space)
      window.rootViewController = UINavigationController(rootViewController: space)
      try await Task.sleep(for: .milliseconds(500))
      let host = try XCTUnwrap(menuHost(in: space.view))
      let menu = space.menu
      // SwiftUI's flush: the panel lays out while isOpen still reads false.
      withObservationTracking { _ = menu.isOpen } onChange: {
        MainActor.assumeIsolated {
          menu.revision &+= 1
          host.setNeedsLayout()
          host.layoutIfNeeded()
        }
      }
      space.openMenu(.files)
      host.layoutIfNeeded()
      // The focused tab is the local prompt, so Files shows its host picker.
      XCTAssertEqual(menu.filesPanes.map(\.id), ["local"], "window \(attempt)")
    }
  }

  private func menuHost(in view: UIView) -> UIView? {
    if view is _UIHostingView<MenuContent> { return view }
    return view.subviews.lazy.compactMap { self.menuHost(in: $0) }.first
  }
}
