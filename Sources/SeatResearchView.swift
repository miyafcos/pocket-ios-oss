import PhotosUI
import SwiftUI
import UIKit

struct SeatResearchView: View {
    @State private var store: SeatResearchStore
    @State private var submission: Task<Void, Never>?
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    let openTalk: @MainActor (Destination) -> Bool

    init(base: String, openTalk: @escaping @MainActor (Destination) -> Bool) {
        _store = State(initialValue: SeatResearchStore(client: SeatResearchClient(launch: LaunchClient(base: base))))
        self.openTalk = openTalk
    }

    var body: some View {
        @Bindable var store = store
        Form {
            Section(Copy.researchQuery) {
                // A TextField cannot take a pasted picture; this text view can
                // (long-press ペースト), the same as the talk composer.
                SeatResearchQueryField(text: $store.query, placeholder: Copy.researchQuery,
                                       editable: !store.editingDisabled,
                                       allowsImages: store.canAttach) { adopt($0) }
                if !store.hasPendingJob && store.queryTooLong {
                    Text(Copy.researchInvalidQuery).font(.footnote).foregroundStyle(.secondary)
                }
                if !store.images.isEmpty || store.uploading > 0 {
                    imageStrip
                }
                if !store.hasPendingJob {
                    attachMenu
                }
            }
            if !store.hasPendingJob {
                Section(Copy.researchDepth) {
                    ForEach(SeatResearchDepth.allCases, id: \.self) { depth in
                        Button {
                            store.depth = depth
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(depth.title).foregroundStyle(.primary)
                                    Text(depth.detail).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if store.depth == depth {
                                    Image(systemName: "checkmark").foregroundStyle(Color("Accent"))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("research.depth.\(depth.rawValue)")
                        .accessibilityAddTraits(store.depth == depth ? [.isSelected] : [])
                    }
                }
                Section {
                    if let agent = store.agent {
                        SeatEntrySpecPickers(agent: agent, selection: $store.spec, prefix: "research")
                    } else if store.loading {
                        ProgressView(Copy.seatEntryMenuLoading)
                    } else {
                        Text(Copy.seatEntryMenuFailed).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                if store.waiting {
                    ProgressView(Copy.researchWaiting).accessibilityIdentifier("research.waiting")
                }
                if let error = store.error {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("research.error")
                }
                if !store.waiting {
                    if store.hasPendingJob {
                        Button(Copy.researchResume) {
                            beginWait { _ = await store.resume(openTalk: openTalk) }
                        }
                        .accessibilityIdentifier("research.resume")
                        Button(Copy.researchStartNew) { store.startNew() }
                            .accessibilityIdentifier("research.startNew")
                        Text(Copy.researchStartNewNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(Copy.researchSubmit) {
                            beginWait { _ = await store.submit(openTalk: openTalk) }
                        }
                        .disabled(!store.canSubmit)
                        .accessibilityIdentifier("research.submit")
                    }
                }
            }
        }
        .navigationTitle(Copy.research)
        .navigationBarTitleDisplayMode(.inline)
        .photosPicker(isPresented: $picking, selection: $picked,
                      maxSelectionCount: max(1, SeatResearchStore.imageLimit - store.images.count - store.uploading),
                      matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            for item in items {
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        store.attachmentUnreadable()
                        return
                    }
                    await store.attach(await Self.reduce(data))
                }
            }
        }
        .task { await store.loadMenu() }
        .onDisappear { submission?.cancel() }
    }

    private var imageStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(store.images) { image in
                    ZStack(alignment: .topTrailing) {
                        // Identifiers sit on the parts: one on the stack would
                        // replace the remove button's own.
                        thumbnail(image.thumbnail)
                            .accessibilityIdentifier("research.image")
                        Button {
                            store.removeImage(image.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                                .font(.system(size: 20))
                        }
                        .buttonStyle(.plain)
                        .offset(x: 6, y: -6)
                        .opacity(store.editingDisabled ? 0 : 1)
                        .disabled(store.editingDisabled)
                        .accessibilityLabel(Copy.researchAttachRemove)
                        .accessibilityIdentifier("research.image.remove")
                    }
                }
                ForEach(0..<store.uploading, id: \.self) { _ in
                    ProgressView()
                        .frame(width: 60, height: 60)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel(Copy.researchAttachUploading)
                }
            }
            .padding(.top, 6)
            .padding(.trailing, 6)
        }
    }

    @ViewBuilder private func thumbnail(_ data: Data?) -> some View {
        if let data, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            Image(systemName: "photo")
                .frame(width: 60, height: 60)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var attachMenu: some View {
        VStack(alignment: .leading, spacing: 4) {
            Menu {
                Button(Copy.researchAttachPick, systemImage: "photo") { picking = true }
                // Only `hasImages` is asked while the menu is built; the board
                // is read when the entry is chosen, which is when iOS may say so.
                Button(Copy.researchAttachPaste, systemImage: "doc.on.clipboard") { paste() }
                    .disabled(!TalkPaste.canPasteImage())
            } label: {
                Label(Copy.researchAttach, systemImage: "photo.on.rectangle")
            }
            .disabled(!store.canAttach || store.waiting)
            .accessibilityIdentifier("research.attach")
            Text(Copy.researchAttachHint).font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// The menu has no cursor to put words at, so they go on the end; the
    /// picture is attached like a picked one.
    private func paste() {
        let paste = TalkPaste.take(preferVideo: false)
        if let text = paste.text { store.query += text }
        if let image = paste.image { adopt(image) }
    }

    private func adopt(_ image: UIImage) {
        Task {
            let jpeg = await Task.detached(priority: .userInitiated) { TalkAttachment.jpeg(image) }.value
            await store.attach(jpeg)
        }
    }

    /// The same reduction the talk screen applies before its upload.
    private static func reduce(_ data: Data) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            UIImage(data: data).flatMap(TalkAttachment.jpeg)
        }.value
    }

    private func beginWait(_ action: @escaping @MainActor () async -> Void) {
        guard submission == nil else { return }
        SeatResearchQueryField.endEditing()
        submission = Task {
            defer { submission = nil }
            await action()
        }
    }
}

/// The question box: a `UITextView` so a copied picture can be pasted into it
/// (`ImagePasteTextView`). Words that come with the picture go in at the cursor.
struct SeatResearchQueryField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let editable: Bool
    let allowsImages: Bool
    let onImage: (UIImage) -> Void
    static let lines = 3...6

    @MainActor static func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ImagePasteTextView {
        let view = ImagePasteTextView()
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "research.query"
        view.accessibilityLabel = placeholder
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.text = text
        let label = UILabel()
        label.text = placeholder
        label.font = view.font
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .placeholderText
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = false
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            label.topAnchor.constraint(equalTo: view.topAnchor, constant: 4)
        ])
        context.coordinator.placeholder = label
        apply(to: view, context: context)
        return view
    }

    func updateUIView(_ view: ImagePasteTextView, context: Context) {
        context.coordinator.parent = self
        // A programmatic change (a reset, a restored question) lands; Japanese
        // being composed is left alone.
        if view.markedTextRange == nil, view.text != text { view.text = text }
        apply(to: view, context: context)
    }

    private func apply(to view: ImagePasteTextView, context: Context) {
        view.isEditable = editable
        view.textColor = editable ? .label : .secondaryLabel
        view.allowsMediaPaste = allowsImages
        view.onPasteImage = onImage
        view.onPasteVideo = nil
        context.coordinator.placeholder?.isHidden = !text.isEmpty
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePasteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let minimum = ceil(font.lineHeight * CGFloat(Self.lines.lowerBound)) + 8
        let maximum = ceil(font.lineHeight * CGFloat(Self.lines.upperBound)) + 8
        uiView.isScrollEnabled = fitting > maximum
        return CGSize(width: width, height: min(maximum, max(minimum, ceil(fitting))))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SeatResearchQueryField
        var placeholder: UILabel?
        init(_ parent: SeatResearchQueryField) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            placeholder?.isHidden = !parent.text.isEmpty
        }
        func textViewDidEndEditing(_ textView: UITextView) { textViewDidChange(textView) }
    }
}
