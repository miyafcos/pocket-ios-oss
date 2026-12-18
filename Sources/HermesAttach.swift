import PhotosUI
import SwiftUI

/// A covered composer can come back. Keep its transfer with the draft, not the button.
@MainActor @Observable final class HermesPhotoSelection {
    private var ticket: UUID?
    @ObservationIgnored private var transfer: Task<Void, Never>?
    private var prepared: (id: UUID, count: Int, images: [String])?
    var ready: UUID? { prepared?.id }
    deinit { transfer?.cancel() }

    private(set) var failure: String?
    var busy: Bool { ticket != nil }

    func begin() -> UUID? {
        guard !busy else { return nil }
        failure = nil
        ticket = UUID()
        return ticket
    }
    func cancel() {
        transfer?.cancel(); transfer = nil; prepared = nil
        ticket = nil; failure = nil
    }
    func prepare(count: Int, load: @escaping @MainActor () async -> [String]) {
        guard count > 0, let id = begin() else { return }
        transfer = Task { [weak self] in
            let images = await load()
            guard !Task.isCancelled, let self, ticket == id else { return }
            prepared = (id, count, images)
            transfer = nil
        }
    }
    // Only the mounted composer writes the draft. A dismissed room must never
    // write its old recovery file over a newly opened room.
    func apply(to attachments: inout [String]) {
        guard let batch = prepared else { return }
        prepared = nil
        finish(batch.id, picked: batch.count, added: batch.images, to: &attachments)
    }
    func finish(_ id: UUID, picked: Int, added: [String], to attachments: inout [String]) {
        guard id == ticket else { return }
        let accepted = added.prefix(max(0, HermesAttachButton.limit - attachments.count))
        attachments.append(contentsOf: accepted)
        ticket = nil
        let failed = picked - accepted.count
        guard failed > 0 else { return }
        let unreadable = picked - added.count
        if accepted.count < added.count {
            let limit = "写真は \(HermesAttachButton.limit) 枚までです。"
            failure = unreadable == 0 ? limit + "\(failed) 枚追加できませんでした。"
                : limit + "追加できなかった \(failed) 枚のうち、\(unreadable) 枚は読み込めませんでした。"
        } else {
            failure = "写真を \(failed) 枚追加できませんでした。もう一度選んでください。"
        }
    }
}

/// Attaching a picture to the harness room: from the photo library, or pasted
/// from the board (a screenshot, a picture copied in another app).
///
/// Either way the picture goes through `TalkAttachment`, the same reduction the
/// talk screen and the web app use, so one full-size phone photo cannot be the
/// difference between a message that sends and a 413. It travels as a data URL
/// inside the message rather than as a separate upload, because that is the
/// shape Hermes reads multimodal content in.
struct HermesAttachButton: View {
    let photos: HermesPhotoSelection
    @Binding var attachments: [String]
    @Binding var draft: String
    var videoBusy = false
    var onVideo: (NSItemProvider) -> Void = { _ in }
    @State private var pickingVideo = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var picking = false

    /// The room's own cap, checked here so the person is stopped at the button
    /// rather than by a refusal after they have typed.
    static let limit = 4

    var body: some View {
        Menu {
            Button("写真を選ぶ", systemImage: "photo") { picking = true }
                .disabled(attachments.count >= Self.limit)
            Button("動画を選ぶ", systemImage: "video") { pickingVideo = true }
            // Only `hasImages` is asked while the menu is built; the board is
            // read when the entry is chosen, which is when iOS may say so.
            Button("画像を貼り付け", systemImage: "doc.on.clipboard") { paste() }
                .disabled(attachments.count >= Self.limit || !TalkPaste.canPasteImage())
            Button("動画を貼り付け", systemImage: "doc.on.clipboard") { paste(preferVideo: true) }
                .disabled(!TalkPaste.canPasteVideo())
        } label: {
            Image(systemName: photos.busy ? "hourglass" : "photo.on.rectangle")
                .font(.system(size: 22))
                .foregroundStyle(attachments.count >= Self.limit ? Color.secondary.opacity(0.4) : HermesLook.accent)
                .frame(width: 34, height: 34)
        }
        .disabled(photos.busy || videoBusy)
        .accessibilityLabel("画像を付ける")
        .accessibilityIdentifier("hermes.attach")
        .photosPicker(isPresented: $picking, selection: Binding(get: { picked }, set: { select($0) }),
                      maxSelectionCount: max(1, Self.limit - attachments.count), matching: .images)
        .sheet(isPresented: $pickingVideo) { VideoPicker(onSelect: onVideo) }
        .task(id: photos.ready) {
            guard !Task.isCancelled, photos.ready != nil else { return }
            photos.apply(to: &attachments)
            picked = []
        }
    }

    private func select(_ items: [PhotosPickerItem]) {
        picked = items
        // Lock sending synchronously, before the task gets its first turn.
        photos.prepare(count: items.count) { await Self.prepare(items) }
    }

    private static func prepare(_ items: [PhotosPickerItem]) async -> [String] {
        var added: [String] = []
        for item in items.prefix(Self.limit) {
            guard !Task.isCancelled else { break }
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data),
                  let jpeg = TalkAttachment.jpeg(image) else { continue }
            added.append("data:image/jpeg;base64," + jpeg.base64EncodedString())
        }
        return added
    }

    /// The menu has no cursor to put words at, so they go on the end of the
    /// draft; the picture is attached like a picked one.
    private func paste(preferVideo: Bool = false) {
        let paste = TalkPaste.take(preferVideo: preferVideo)
        if let text = paste.text { draft = draft.isEmpty ? text : draft + text }
        if let image = paste.image { Self.attach(image, to: &attachments) }
        if let video = paste.video { onVideo(video) }
    }

    /// A pasted picture into the room's list, if there is room and it reduces
    /// under the limit. Returns whether it went in.
    @discardableResult
    static func attach(_ image: UIImage, to attachments: inout [String]) -> Bool {
        guard attachments.count < limit, let url = HermesPastedImage.dataURL(image) else { return false }
        attachments.append(url)
        return true
    }
}
