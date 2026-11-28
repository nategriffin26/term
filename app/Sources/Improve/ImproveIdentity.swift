import UIKit

/// Names the screen a window shows: a stable view name and the few params that
/// identify it (a tab's place, a host alias, a tmux session name). Never what a
/// terminal shows or a file holds.
@MainActor
enum ImproveIdentity {
  static func screen(in window: UIWindow) -> ImproveScreen {
    switch ImproveWindow.topController(in: window) {
    case is HistoryViewController: return ImproveScreen(name: "history")
    case is DiagramViewer: return ImproveScreen(name: "diagram")
    default: break
    }
    guard let space = ImproveWindow.space(in: window) else { return ImproveScreen(name: "terminal") }
    let menu = space.menu
    guard menu.isOpen else { return terminal(of: space) }
    switch menu.tab {
    case .sessions:
      return ImproveScreen(name: "menu.sessions", params: menu.sessionsPage == .new ? ["page": "new"] : [:])
    case .tmux: return ImproveScreen(name: "menu.tmux")
    case .files:
      return ImproveScreen(name: "menu.files", params: space.focusedTab?.hostName.map { ["host": $0] } ?? [:])
    case .screen: return ImproveScreen(name: "menu.screen")
    case .settings:
      return ImproveScreen(name: "menu.settings" + (menu.settingsPath.last.map { "." + $0.identityName } ?? ""))
    }
  }

  private static func terminal(of space: SpaceController) -> ImproveScreen {
    var params: [String: String] = [:]
    if let tab = space.focusedTab {
      if let index = space.tabs.firstIndex(where: { $0 === tab }) { params["tab"] = String(index + 1) }
      if let host = tab.hostName {
        params["host"] = host
        if let session = tab.tmuxSession { params["tmux"] = session }
      }
    }
    return ImproveScreen(name: "terminal", params: params)
  }
}

extension SettingsPage {
  /// The page's name in a screen identity.
  var identityName: String {
    switch self {
    case .hosts: "hosts"
    case .host: "host"
    case .newHost: "newHost"
    case .keys: "keys"
    case .key: "key"
    case .generateKey: "generateKey"
    case .importKey: "importKey"
    case .appearance: "appearance"
    case .themes: "themes"
    case .fontFamily: "fontFamily"
    case .keyboard: "keyboard"
    case .voice: "voice"
    case .about: "about"
    case .notifications: "notifications"
    case .macUnlock: "macUnlock"
    }
  }
}
