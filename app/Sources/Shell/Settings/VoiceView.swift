import HexDictation
import SwiftUI

/// Settings › Voice: where dictation turns speech into text, that engine's
/// settings, and the words to get right. On this iPhone: Hex's style and
/// cleanup switches, and the speech model's download while it isn't ready.
/// Through OpenRouter: the key (kept in the Keychain), the model and its cleanup.
struct VoiceView: View {
  @Bindable private var settings = AppSettings.shared
  @State private var key = Keychain.openRouterKey() ?? ""
  /// A model id typed in, when it is none of the listed ones.
  @State private var other: String
  /// A word being typed into Words to Get Right.
  @State private var word = ""
  /// The last word typed did not fit (`DictationWords.length`).
  @State private var full = false
  /// Hex's speech model and cleanup tagger, as they download and load.
  @State private var status: HexStatus?

  init() {
    let model = AppSettings.shared.voiceModel
    _other = State(initialValue: VoiceModel.named(model) == nil ? model : "")
  }

  var body: some View {
    SettingsPageView(title: "Voice") {
      List {
        ListSection {
          LabeledContent("Engine") {
            CapsuleSegmented(options: [(VoiceEngine.onDevice, "iPhone"), (.openRouter, "OpenRouter")],
                             selection: settings.voiceEngine, fills: false) { engine in
              withAnimation(Chrome.spring) { settings.voiceEngine = engine }
            }
          }
          if settings.voiceEngine == .onDevice { speechModel }
        }
        switch settings.voiceEngine {
        case .onDevice: onDevice
        case .openRouter: openRouter
        }
        ListSection("Words to Get Right") {
          ForEach(settings.dictationWords, id: \.self) { word in
            Text(word)
              .font(Chrome.mono(.body))
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button("Remove", role: .destructive) {
                  settings.dictationWords.removeAll { $0 == word }
                  full = false
                }
                  .tint(Chrome.swipeBad)
              }
          }
          TextField("Add a Word", text: $word, prompt: Text("Add a Word").foregroundStyle(Chrome.faint))
            .font(Chrome.mono(.body))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .onSubmit(add)
        } footer: {
          if full {
            Text("No room for another word. Remove one first.").font(Chrome.font(.secondary)).foregroundStyle(Chrome.bad)
          }
        }
      }
      .chromeList()
    }
    .task {
      for await update in HexDictation.statusUpdates() { status = update }
    }
    .onDisappear {
      add()
      // Speech held for a bad key or model goes again once they are fixed.
      Dictation.shared.retry()
    }
  }

  /// Where the speech model stands, while it isn't ready: one row, what it
  /// is doing on the left and its progress or the way forward on the right.
  @ViewBuilder private var speechModel: some View {
    switch status?.speechModel ?? .ready {
    case .notDownloaded(let wait):
      switch wait {
      case .wifi:
        LabeledContent("Waiting for Wi-Fi") {
          Button("Use Mobile Data", action: OnDeviceEngine.useMobileData).foregroundStyle(Chrome.accent)
        }
      case .space:
        Text("Not Enough Space")
      case nil:
        Text("Not Downloaded")
      }
    case .downloading(let received, let total):
      ValueRow("Downloading", "\(Self.megabytes(received)) of \(Self.megabytes(total)) MB")
    case .preparing:
      LabeledContent("Getting Ready") { ProgressView() }
    case .failed(let message):
      LabeledContent {
        Button("Try Again", action: OnDeviceEngine.retry).foregroundStyle(Chrome.accent)
      } label: {
        Text(message).lineLimit(2)
      }
    case .unavailable(let message):
      Text(message)
    case .downloaded, .ready:
      EmptyView()
    }
  }

  /// Hex's style and switches.
  @ViewBuilder private var onDevice: some View {
    Section {
      CapsuleSegmented(options: DictationStyle.allCases.map { ($0, $0.rawValue.capitalized) },
                       selection: settings.dictationStyle) { settings.dictationStyle = $0 }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    } header: {
      SectionLabel("Style")
    }
    ListSection("Cleanup") {
      Toggle("Clean Up What I Say", isOn: $settings.cleansUpOnDevice)
      Toggle("Format Lists", isOn: $settings.formatsLists)
      Toggle("Spoken Punctuation", isOn: $settings.spokenPunctuation)
      Toggle("Numbers as Digits", isOn: $settings.numbersAsDigits)
      Toggle("End with a Period", isOn: $settings.endsWithPeriod)
      Toggle("Lowercase", isOn: $settings.lowercasesDictation)
    }
  }

  /// The key, the model and its cleanup.
  @ViewBuilder private var openRouter: some View {
    ListSection("OpenRouter") {
      LabeledContent("API Key") {
        SecureField("API Key", text: $key, prompt: Text("Required").foregroundStyle(Chrome.faint))
          .font(Chrome.mono(.body))
          .multilineTextAlignment(.trailing)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .onChange(of: key) { settings.setOpenRouterKey(key.trimmingCharacters(in: .whitespacesAndNewlines)) }
      }
    }
    ListSection("Model") {
      ForEach(VoiceModel.menu) { model in
        ChoiceRow(chosen: other.isEmpty && settings.voiceModel == model.id) {
          other = ""
          settings.voiceModel = model.id
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(model.name)
            Text(model.id).font(Chrome.mono(.secondary)).foregroundStyle(Chrome.muted)
              .lineLimit(1).minimumScaleFactor(0.75)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          ValueText(String(format: "$%.2f/h", model.dollarsPerHour))
        }
      }
      LabeledContent("Other") {
        TextField("Other", text: $other, prompt: Text("provider/model").foregroundStyle(Chrome.faint))
          .font(Chrome.mono(.body))
          .multilineTextAlignment(.trailing)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .onChange(of: other) {
            let id = other.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.voiceModel = id.isEmpty ? VoiceModel.recommended.id : id
          }
      }
    }
    ListSection("Cleanup") {
      Toggle("Clean Up Dictation", isOn: $settings.cleansUpDictation)
      ValueRow("Model", DictationCleanup.modelName)
    } footer: {
      Text("Needs a connection.").font(Chrome.font(.secondary)).foregroundStyle(Chrome.muted)
    }
  }

  /// Whole megabytes, as the download counts them.
  private static func megabytes(_ bytes: Int64) -> String { "\(bytes / 1_000_000)" }

  /// The typed word joins the list as written, once; one that does not fit
  /// stays in the field and the section says so.
  private func add() {
    guard let words = DictationWords.adding(word, to: settings.dictationWords) else {
      full = true
      return
    }
    full = false
    word = ""
    if words != settings.dictationWords { settings.dictationWords = words }
  }

  /// The root row's value: the engine, or for OpenRouter its model's own name, or what is missing.
  static var summary: String {
    switch AppSettings.shared.voiceEngine {
    case .onDevice:
      return "iPhone"
    case .openRouter:
      guard AppSettings.shared.hasOpenRouterKey else { return "No Key" }
      let model = AppSettings.shared.voiceModel
      return VoiceModel.named(model)?.name ?? model.split(separator: "/").last.map(String.init) ?? model
    }
  }
}
