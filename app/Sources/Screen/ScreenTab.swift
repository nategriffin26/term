import SwiftUI

/// The menu's Screen tab: the remembered Mac's screen, or with none
/// remembered the pick page of saved hosts. Fold mode shows it above the fold.
struct ScreenTab: View {
  let session: ScreenSession
  var role = ScreenView.Role.tab
  @State private var password = ""

  var body: some View {
    Group {
      if session.host == nil {
        ScreenHostPicker { session.choose($0) }
      } else {
        ZStack {
          ScreenViewHost(session: session, role: role)
          ScreenStateView(session: session)
        }
      }
    }
    .background(Chrome.bg)
    .alert("Mac Password", isPresented: Binding(
      get: { session.passwordPrompt != nil },
      set: { if !$0 { session.passwordPrompt = nil; password = "" } }
    )) {
      SecureField("Password", text: $password)
      Button(session.passwordPrompt == .signIn ? "Sign In" : "Type") {
        if let prompt = session.passwordPrompt { session.savePassword(password, for: prompt) }
        password = ""
      }
      Button("Cancel", role: .cancel) { password = "" }
    }
  }
}

private struct ScreenViewHost: UIViewRepresentable {
  let session: ScreenSession
  let role: ScreenView.Role

  func makeUIView(context: Context) -> ScreenView { ScreenView(session: session, role: role) }
  func updateUIView(_ view: ScreenView, context: Context) {}
}

/// Which Mac to show: the saved hosts.
private struct ScreenHostPicker: View {
  let choose: (Host) -> Void
  private let config = ConfigStore.shared

  var body: some View {
    if config.hosts.isEmpty {
      VStack(spacing: Chrome.Space.xs) {
        Text("No hosts").font(Chrome.font(.body, .semibold)).foregroundStyle(Chrome.fg)
        Text("Add one in Settings › Hosts").font(Chrome.font(.secondary)).foregroundStyle(Chrome.muted)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .padding(.top, 72)
    } else {
      ScrollView {
        InsetGroup(dividerInset: Row.symbolInset) {
          ForEach(config.hosts) { host in
            Row(symbol: "desktopcomputer", title: host.alias, detail: "\(host.user)@\(host.hostname)", mono: true) { choose(host) }
          }
        }
        .padding(.top, Chrome.Space.s)
      }
    }
  }
}

/// Over the picture while it can't show or be driven: one line, and the
/// action that fixes it.
private struct ScreenStateView: View {
  let session: ScreenSession
  private let unlock = MacUnlock.shared
  @State private var copied = false
  /// Why the last Unlock failed; it goes after a few seconds, like the host's notices.
  @State private var unlockNotice: String?

  private var mac: String { session.macName.isEmpty ? session.host?.alias ?? "the Mac" : session.macName }

  /// The Mac is locked and Term is enrolled with its unlock helper.
  private var offersUnlock: Bool { session.locked && unlock.isEnrolled }

  var body: some View {
    ZStack {
      switch session.phase {
      case .connecting:
        message {
          ProgressView().tint(Chrome.muted)
          Text("Connecting to \(mac)").font(Chrome.font(.body, .medium)).foregroundStyle(Chrome.fg2)
        } actions: { hostsButton }
      case .hostNotRunning:
        switch session.sharing {
        case .live:
          EmptyView()
        case .off, .signingIn, .held:
          message {
            ProgressView().tint(Chrome.muted)
            Text("Connecting to \(mac)").font(Chrome.font(.body, .medium)).foregroundStyle(Chrome.fg2)
          } actions: { hostsButton }
        case .needsPassword, .failed:
          message {
            title("Install Term Screen Host on \(mac)")
            commandChip("scripts/install-screen-host.sh")
            if case .failed(let reason) = session.sharing { detail(reason) }
          } actions: {
            passwordButton()
            Button("Try Again") { session.reconnect() }.buttonStyle(CapsuleButtonStyle(kind: .standard))
            hostsButton
          }
        }
      case .unreachable(let reason):
        message {
          title("Can't reach \(mac)")
          detail(reason)
        } actions: {
          Button("Try Again") { session.reconnect() }.buttonStyle(CapsuleButtonStyle(kind: .prominent))
          hostsButton
        }
      case .lost(let reason):
        message {
          title("Connection to \(mac) lost")
          detail(reason)
        } actions: {
          Button("Reconnect") { session.reconnect() }.buttonStyle(CapsuleButtonStyle(kind: .prominent))
          hostsButton
        }
      case .live:
        if session.locked {
          sharingState("\(mac) is locked")
        } else if session.needsAccess {
          sharingState("Term Screen Host needs access on \(mac)")
        }
      }
      VStack(spacing: Chrome.Space.s) {
        // Screen Sharing shows the lock screen with no message over it: Unlock sits above the banners.
        if session.phase == .live, session.sharing == .live, offersUnlock { unlockButton }
        Group {
          if let grants = missingGrants { banner("Allow Term Screen Host in \(grants)") }
          if let notice = session.notice { banner(notice).transition(.opacity) }
          if let unlockNotice { banner(unlockNotice).transition(.opacity) }
        }
        .allowsHitTesting(false)
      }
      .padding(Chrome.Space.m)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    .animation(Chrome.fade, value: session.phase)
    .animation(Chrome.fade, value: session.notice)
    .animation(Chrome.fade, value: session.sharing)
    .animation(Chrome.fade, value: unlockNotice)
    .task(id: unlockNotice) {
      guard unlockNotice != nil else { return }
      do {
        try await Task.sleep(for: .seconds(4))
        unlockNotice = nil
      } catch {}
    }
  }

  /// Over Screen Sharing's picture while the host lacks its grants: what to approve in System Settings.
  private var missingGrants: String? {
    guard session.phase == .live, !session.locked, session.needsAccess, session.sharing == .live else { return nil }
    let grants = [session.access.screen ? nil : "Screen & System Audio Recording",
                  session.access.input ? nil : "Accessibility"]
    return grants.compactMap { $0 }.joined(separator: " and ")
  }

  /// Screen Sharing standing in for the host: signing in, or what it needs to.
  @ViewBuilder
  private func sharingState(_ text: String) -> some View {
    switch session.sharing {
    case .live:
      EmptyView()
    case .off, .signingIn, .held:
      message {
        ProgressView().tint(Chrome.muted)
        Text(text).font(Chrome.font(.body, .medium)).foregroundStyle(Chrome.fg2)
      } actions: {
        if offersUnlock { unlockButton }
      }
    case .needsPassword:
      message { title(text) } actions: {
        if offersUnlock { unlockButton }
        passwordButton(offersUnlock ? .standard : .prominent)
      }
    case .failed(let reason):
      message {
        title(text)
        detail(reason)
      } actions: {
        if offersUnlock { unlockButton }
        Button("Try Again") { session.startSharing() }.buttonStyle(CapsuleButtonStyle(kind: .standard))
        passwordButton(offersUnlock ? .standard : .prominent)
      }
    }
  }

  private func passwordButton(_ kind: CapsuleButtonStyle.Kind = .prominent) -> some View {
    Button("Sign In") { session.passwordPrompt = .signIn }
      .buttonStyle(CapsuleButtonStyle(kind: kind))
  }

  /// Unlocks through mac-remote-unlock after Face ID; the host's unlock news then clears the lock.
  private var unlockButton: some View {
    Button {
      unlockNotice = nil
      Task { unlockNotice = await unlock.wake() }
    } label: {
      HStack(spacing: Chrome.Space.s) {
        if unlock.busy {
          ProgressView().controlSize(.small).tint(Chrome.onAccent)
        } else {
          Image(systemName: "faceid").font(Chrome.symbol(.inline))
        }
        Text("Unlock")
      }
    }
    .buttonStyle(CapsuleButtonStyle(kind: .prominent))
    .disabled(unlock.busy)
  }

  private func message<Body: View, Actions: View>(@ViewBuilder _ body: () -> Body, @ViewBuilder actions: () -> Actions) -> some View {
    VStack(spacing: Chrome.Space.m) {
      body()
      HStack(spacing: Chrome.Space.s) { actions() }.padding(.top, Chrome.Space.xs)
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, Chrome.Space.xl)
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Chrome.bg)
  }

  private func title(_ text: String) -> some View {
    Text(text).font(Chrome.font(.body, .semibold)).foregroundStyle(Chrome.fg)
  }

  @ViewBuilder
  private func detail(_ text: String) -> some View {
    if !text.isEmpty { Text(text).font(Chrome.mono(.secondary)).foregroundStyle(Chrome.muted) }
  }

  /// A command to run on the Mac; a tap copies it.
  private func commandChip(_ command: String) -> some View {
    Button {
      UIPasteboard.general.string = command
      Haptics.selection()
      copied = true
    } label: {
      HStack(spacing: Chrome.Space.s) {
        Text(command).font(Chrome.mono(.secondary, .medium)).foregroundStyle(Chrome.fg)
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(Chrome.symbol(.inline))
          .foregroundStyle(copied ? Chrome.accent : Chrome.fg2)
      }
      .padding(.horizontal, Chrome.Space.m)
      .frame(height: Chrome.Size.control)
      .background(Capsule().fill(Chrome.fill2))
      .contentShape(Capsule())
    }
    .buttonStyle(PressScale())
    .accessibilityLabel("Copy \(command)")
  }

  private var hostsButton: some View {
    Button("Hosts") { session.disconnect() }.buttonStyle(CapsuleButtonStyle(kind: .plain))
  }

  private func banner(_ text: String) -> some View {
    Text(text)
      .font(Chrome.font(.secondary, .medium))
      .foregroundStyle(Chrome.fg)
      .multilineTextAlignment(.center)
      .padding(.horizontal, Chrome.Space.l)
      .padding(.vertical, Chrome.Space.s)
      .background(Capsule().fill(Chrome.raised).overlay(Capsule().strokeBorder(Chrome.line2, lineWidth: 1)))
  }
}
