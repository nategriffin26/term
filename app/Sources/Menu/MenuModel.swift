import SwiftUI
import UIKit

/// The panel's tabs, in order. A new capability is a new case plus its view
/// in MenuContent; the header and the dock follow this list.
enum MenuTab: String, CaseIterable, Identifiable {
  case sessions, tmux, files, screen, settings

  var id: String { rawValue }

  var title: String {
    switch self {
    case .sessions: "Sessions"
    case .tmux: "tmux"
    case .files: "Files"
    case .screen: "Screen"
    case .settings: "Settings"
    }
  }

  var symbol: String {
    switch self {
    case .sessions: "square.grid.2x2"
    case .tmux: "rectangle.stack"
    case .files: "folder"
    case .screen: "rectangle.and.hand.point.up.left"
    case .settings: "gearshape"
    }
  }

  /// The open tab's glyph: the filled variant.
  var selectedSymbol: String { symbol + ".fill" }
}

/// Pages of the Sessions tab.
enum SessionsPage: Equatable {
  case overview
  case new
}

/// A window's sessions as the overview shows them.
struct SessionGroup: Identifiable {
  let space: SpaceController
  let tabs: [Tab]
  var id: ObjectIdentifier { ObjectIdentifier(space) }
}

/// State the panel's SwiftUI content reads; actions go to the window's
/// SpaceController.
@MainActor @Observable
final class MenuModel {
  static let lastTabKey = "menu.lastTab"

  var tab: MenuTab {
    didSet {
      renotify(\.tab)
      if isOpen, tab != oldValue { DiagnosticLog.record(.menu, "tab", "tab=\(tab)") }
      UserDefaults.standard.set(tab.rawValue, forKey: Self.lastTabKey)
      updateThumbnails()
      updateScreen()
      onChange?()
    }
  }
  var sessionsPage = SessionsPage.overview
  /// Bumped on every opening; Settings is rebuilt on it, so it starts at its root.
  private(set) var settingsGeneration = 0
  /// A Settings page to open on instead of the root, for this opening only.
  @ObservationIgnored var settingsStart: SettingsPage?
  /// The Settings pages open, root first; Improve names the screen by the last.
  @ObservationIgnored var settingsPath: [SettingsPage] = []
  /// Every tab but Files opens at its root page; Files resumes where he left it.
  var isOpen = false {
    didSet {
      renotify(\.isOpen)
      if isOpen != oldValue { DiagnosticLog.record(.menu, isOpen ? "opened" : "closed", "tab=\(tab)") }
      if !isOpen {
        tmuxTarget = nil
        settingsStart = nil
      }
      if isOpen, !oldValue {
        cameFrom = space?.focusedTab?.id
        resetPages()
      }
      updateThumbnails()
      updateScreen()
      onChange?()
    }
  }
  /// Bumped when any window's tabs or their names change.
  var revision = 0
  /// The tab whose terminal is zooming into or out of its tile: the tile
  /// leaves its screen empty for it.
  var zooming: UUID? {
    didSet {
      if (zooming == nil) != (oldValue == nil) { DiagnosticLog.record(.menu, zooming == nil ? "zoom-ended" : "zoom-began") }
    }
  }
  /// The tab focused when the panel opened: the overview outlines its window.
  private(set) var cameFrom: UUID?

  @ObservationIgnored weak var space: SpaceController?
  /// Runs when the open tab or open state changes (the dock follows it).
  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored let thumbnails = ThumbnailRenderer()
  /// The tmux tab's long-press preview of a session's screen.
  @ObservationIgnored let tmuxPreviews = ThumbnailRenderer()
  /// The host the tmux tab lists first while open (`tmux host` at the prompt).
  var tmuxTarget: String?
  /// The tmux tab shows checkboxes, to close several sessions at once.
  var tmuxSelecting = false {
    didSet { if !tmuxSelecting { tmuxSelection = [] } }
  }
  /// Rows checked while selecting, by `TmuxTab.rowID`.
  var tmuxSelection = Set<String>()
  /// Rows opening a session while its existing terminals are being checked.
  var tmuxOpening = Set<String>()
  /// The Sessions overview shows checkboxes, to clear or close several sessions at once.
  var sessionsSelecting = false {
    didSet { if !sessionsSelecting { sessionsSelection = [] } }
  }
  /// Sessions checked while selecting, by tab id.
  var sessionsSelection = Set<UUID>()
  /// The Screen tab's Mac, connected while the window lives; it streams only while shown.
  @ObservationIgnored let screen = ScreenSession()
  /// Fold mode is up in this window: the Mac shows above the fold, whatever the panel shows.
  var foldMode = false {
    didSet { updateScreen() }
  }

  init() {
    tab = UserDefaults.standard.string(forKey: Self.lastTabKey).flatMap(MenuTab.init(rawValue:)) ?? .sessions
  }

  /// Tells observers again that `keyPath` changed, now that its new value is
  /// stored. SwiftUI can run a view's body inside a property's willSet (a
  /// pending ScrollView commit flushes its graph there), where the body reads
  /// the old value and then misses the change (forums.swift.org/t/90131).
  /// Opening the menu on Files left the tab empty that way, with no list,
  /// spinner or error, in about 1 run of scripts/verify in 7.
  private func renotify<Value>(_ keyPath: KeyPath<MenuModel, Value>) {
    withMutation(keyPath: keyPath) {}
  }

  private func updateThumbnails() {
    thumbnails.isActive = isOpen && tab == .sessions
    if !isOpen || tab != .tmux { tmuxSelecting = false }
    if !isOpen || tab != .sessions { sessionsSelecting = false }
  }

  private func updateScreen() {
    screen.setFold(foldMode)
    screen.setShown(foldMode || (isOpen && tab == .screen))
  }

  /// Sub-pages from the last opening are gone before the panel shows, with
  /// no slide back to the root.
  private func resetPages() {
    var quiet = Transaction()
    quiet.disablesAnimations = true
    withTransaction(quiet) {
      sessionsPage = .overview
      settingsGeneration += 1
    }
  }

  /// This window's sessions first, then other open windows'.
  var groups: [SessionGroup] {
    _ = revision
    guard let space else { return [] }
    let others = SpaceController.live.filter { $0 !== space && $0.view.window != nil }
    return ([space] + others).map { SessionGroup(space: $0, tabs: $0.tabs) }
  }

  var currentTab: Tab? {
    _ = revision
    return space?.focusedTab
  }

  /// Every window's tabs attached to tmux session `name` on `host`'s server.
  func tabs(on host: Host, session name: String) -> [Tab] {
    _ = revision
    return SpaceController.live.flatMap(\.tabs).filter { $0.tmuxSession == name && $0.target.map { TmuxStore.shared.sameServer($0, host) } == true }
  }

  /// Files panes opened in this window, one per host, kept for its lifetime
  /// so each stays where he left it.
  @ObservationIgnored private(set) var filesPanes: [FilesPaneEntry] = []
  /// The pane the Files tab showed last.
  @ObservationIgnored private(set) var shownFilesPane: String?
  /// Each pane's browser once it has one, by pane id.
  @ObservationIgnored private var browsers: [String: FilesBrowser] = [:]

  func register(_ browser: FilesBrowser, forPane id: String) {
    browsers[id] = browser
  }

  /// The browser on screen when the Files tab is: ⌘V pastes into its folder.
  var shownBrowser: FilesBrowser? {
    shownFilesPane.flatMap { browsers[$0] }
  }

  /// The Files pane for the focused tab's host, registered on first use.
  func filesPane() -> FilesPaneEntry {
    let tab = currentTab
    let target = tab?.hostName != nil ? tab?.target : nil
    let id = target.map { "\($0.user)@\($0.knownHostsKey)" } ?? "local"
    shownFilesPane = id
    if let known = filesPanes.first(where: { $0.id == id }) { return known }
    let entry = FilesPaneEntry(id: id, spec: target.map(Tab.spec(for:)))
    filesPanes.append(entry)
    return entry
  }
}

/// One Files pane: a remote host's, or the local prompt's (where he picks a host).
struct FilesPaneEntry: Identifiable {
  /// "user@hostname:port", or "local".
  let id: String
  let spec: ConnectSpec?
}
