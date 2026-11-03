import PhotosUI
import SwiftUI

/// Hosts the sheet; `onDismiss` runs once it is gone, whichever way it went.
final class ImproveSheetController: UIHostingController<ImproveSheet> {
  var onDismiss: (() -> Void)?

  @MainActor
  init(model: ImproveModel) {
    super.init(rootView: ImproveSheet(model: model, close: {}))
    rootView.close = { [weak self] in self?.dismiss(animated: true) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("not used") }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed { onDismiss?() }
  }
}

/// The screen as it was, a note, optional photos; Send in the toolbar.
struct ImproveSheet: View {
  @Bindable var model: ImproveModel
  var close: () -> Void
  @State private var picked: [PhotosPickerItem] = []
  @FocusState private var focused: Bool

  private var sending: Bool { model.phase == .sending }

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: Chrome.Space.m) {
        attachments
        TextEditor(text: $model.note)
          .focused($focused)
          .scrollContentBackground(.hidden)
          .font(Chrome.font(.body))
          .foregroundStyle(Chrome.fg)
          .overlay(alignment: .topLeading) {
            if model.note.isEmpty {
              Text("What to change")
                .font(Chrome.font(.body))
                .foregroundStyle(Chrome.faint)
                .padding(.top, 8)
                .padding(.leading, 5)
                .allowsHitTesting(false)
            }
          }
          .disabled(sending)
        Text(failure ?? " ")
          .font(Chrome.font(.secondary))
          .foregroundStyle(Chrome.bad)
          .lineLimit(1)
          .padding(.leading, 5)
      }
      .padding(.horizontal, Chrome.Space.l)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", action: close)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button { Task { await model.send() } } label: {
            Text("Send").fontWeight(.semibold).opacity(sending ? 0 : 1)
              .overlay { if sending { ProgressView() } }
          }
          .disabled(!model.canSend)
        }
      }
    }
    .background(Chrome.raised)
    .tint(Chrome.accent)
    .preferredColorScheme(Chrome.colorScheme)
    .interactiveDismissDisabled(sending)
    .presentationBackground(Chrome.raised)
    .task { focused = true }
    .onChange(of: picked) { _, items in
      guard !items.isEmpty else { return }
      Task {
        await model.add(items)
        picked = []
      }
    }
    .onChange(of: model.phase) { _, phase in
      if phase == .sent { close() }
    }
  }

  private var failure: String? {
    if case .failed(let message) = model.phase { return message }
    return nil
  }

  private var attachments: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: Chrome.Space.s) {
        thumbnail(model.screenshot)
        ForEach(model.photos) { photo in
          thumbnail(photo.image)
            .overlay(alignment: .topTrailing) {
              Button { model.remove(photo) } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                  .foregroundStyle(Chrome.fg, Chrome.bg)
                  .padding(4)
              }
              .accessibilityLabel("Remove photo")
            }
        }
        PhotosPicker(selection: $picked, matching: .images) {
          Image(systemName: "photo.badge.plus")
            .font(Chrome.symbol(.control))
            .foregroundStyle(Chrome.fg2)
            .frame(width: 56, height: Self.thumbHeight)
            .background(Chrome.fill, in: RoundedRectangle(cornerRadius: Chrome.Radius.thumb))
        }
        .accessibilityLabel("Add photos")
      }
    }
    .frame(height: Self.thumbHeight)
  }

  private static let thumbHeight: CGFloat = 96

  private func thumbnail(_ image: UIImage) -> some View {
    Image(uiImage: image)
      .resizable()
      .scaledToFit()
      .frame(height: Self.thumbHeight)
      .clipShape(RoundedRectangle(cornerRadius: Chrome.Radius.thumb))
      .overlay(RoundedRectangle(cornerRadius: Chrome.Radius.thumb).stroke(Chrome.line, lineWidth: 1))
  }
}
