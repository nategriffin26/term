import SwiftUI

/// Settings › Mac Unlock: Term enrolled with mac-remote-unlock on the Mac,
/// so the Screen tab can unlock and lock it after Face ID.
struct MacUnlockView: View {
  private let unlock = MacUnlock.shared
  @Environment(\.screenHostname) private var screenHostname
  @State private var mac = ""
  @State private var code = ""
  @State private var failure: String?
  @State private var confirmForget = false

  var body: some View {
    SettingsPageView(title: "Mac Unlock") {
      if !unlock.isEnrolled {
        if unlock.busy {
          ProgressView()
        } else {
          Button("Enroll", action: enroll)
            .buttonStyle(CapsuleButtonStyle())
            .disabled(!canEnroll)
            .opacity(canEnroll ? 1 : 0.4)
        }
      }
    } content: {
      List {
        if let address = unlock.baseURL?.host() {
          ListSection {
            ValueRow("Mac", address)
          } footer: {
            note("Unlock and Lock Mac in the Screen tab ask for Face ID.")
          }
          ListSection {
            Button("Forget", role: .destructive) { confirmForget = true }
              .foregroundStyle(Chrome.bad)
          }
        } else {
          ListSection {
            field("Mac", $mac, prompt: "mac.tailnet.ts.net", keyboard: .URL)
            field("Code", $code, prompt: "Required", keyboard: .asciiCapable)
          } footer: {
            if let failure {
              Text(failure).font(Chrome.font(.secondary)).foregroundStyle(Chrome.bad)
            } else {
              note("Run mac-remote-unlock enroll on the Mac and paste the code it prints.")
            }
          }
        }
      }
      .chromeList()
    }
    .onAppear {
      if mac.isEmpty, let host = screenHostname, host.hasSuffix(".ts.net") { mac = host }
    }
    .confirmationDialog("Forget Mac Unlock?", isPresented: $confirmForget, titleVisibility: .visible) {
      Button("Forget", role: .destructive) { unlock.forget() }
    } message: {
      Text("Term deletes its unlock token. The Mac keeps it until you revoke it there.")
    }
  }

  private var canEnroll: Bool { MacUnlock.baseURL(forMac: mac) != nil && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  private func enroll() {
    failure = nil
    Task {
      failure = await unlock.enroll(mac: mac, code: code)
      if failure == nil { code = "" }
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(Chrome.font(.secondary)).foregroundStyle(Chrome.muted)
  }

  private func field(_ title: String, _ text: Binding<String>, prompt: String, keyboard: UIKeyboardType) -> some View {
    LabeledContent(title) {
      TextField(title, text: text, prompt: Text(prompt).foregroundStyle(Chrome.faint))
        .font(Chrome.mono(.body))
        .multilineTextAlignment(.trailing)
        .keyboardType(keyboard)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }
  }
}
