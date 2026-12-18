import SwiftUI
import UIKit
import ImageIO

/// Bound the decoded pixels to the requested point size and display scale.
/// Fit uses the limiting axis. A square grid needs enough pixels to fill its
/// shorter axis, but even a panorama gets at most two box widths of overscan.
struct HermesImageSize: Hashable, Sendable {
    let width, height: Int
    let fill: Bool
    init(_ box: CGSize, scale: CGFloat, fill: Bool = false) {
        width = max(1, Int(ceil(box.width * scale)))
        height = max(1, Int(ceil(box.height * scale)))
        self.fill = fill
    }
    func limit(for source: CGSize) -> Int {
        let x = CGFloat(width) / source.width, y = CGFloat(height) / source.height
        let ratio = min(1, fill ? max(x, y) : min(x, y))
        let longest = max(source.width, source.height)
        return max(1, min(Int((longest * ratio).rounded()), max(width, height) * (fill ? 2 : 1)))
    }
    static func fit(_ size: CGSize?, in box: CGSize) -> CGSize {
        guard let size, size.width > 0, size.height > 0 else { return CGSize(width: 160, height: 120) }
        if size.width * box.height >= box.width * size.height {
            return CGSize(width: box.width, height: box.width * size.height / size.width)
        }
        return CGSize(width: box.height * size.width / size.height, height: box.height)
    }
}

@MainActor final class HermesImageLoader {
    static let shared = HermesImageLoader()
    private struct Key: Hashable { let source: String; let size: HermesImageSize }
    private enum Variant: Equatable, Sendable {
        case shape, thumbnail(HermesImageSize), original
    }
    /// Both sizes come from the same file. A rounded thumbnail is never a source of metadata.
    struct Picture: Sendable {
        let pixels: CGSize
        let image: UIImage?
    }
    private struct Reader {
        let variant: Variant
        let continuation: CheckedContinuation<Picture?, Never>
    }
    /// One owner of a URL from the first request through the last decode. A reader
    /// leaving the screen relinquishes its own interest, never somebody else's.
    @MainActor private final class Load {
        let source: String
        let session: URLSession
        let generation: Int
        var readers: [UUID: Reader] = [:]
        var task: Task<Void, Never>?

        init(_ source: String, _ session: URLSession, _ generation: Int) {
            self.source = source
            self.session = session
            self.generation = generation
        }
        var next: Variant? {
            if readers.values.contains(where: { $0.variant == .original }) { return .original }
            return readers.values.first(where: { $0.variant != .shape })?.variant ?? readers.values.first?.variant
        }
        func finish(_ result: Picture?, for variant: Variant? = nil) {
            for (id, reader) in readers where variant == nil || reader.variant == variant || reader.variant == .shape {
                readers[id] = nil
                reader.continuation.resume(returning: result)
            }
        }
    }

    private var cache: TalkBoundedCache<Key, Picture>
    private var sizes = TalkBoundedCache<String, CGSize>(512, 1_048_576)
    private var files = TalkBoundedCache<String, Data>(32, 16 * 1024 * 1024)
    private var loads: [String: Load] = [:]
    private var queue: [Load] = []
    private var active = 0
    private var generation = 0
    var cachedBytes: Int { cache.used }

    init(byteLimit: Int = 48 * 1024 * 1024) { cache = TalkBoundedCache(60, byteLimit) }

    func knownSize(for source: String) -> CGSize? { sizes[source] }

    func purge() {
        generation += 1
        cache.removeAll(); sizes.removeAll(); files.removeAll()
        // Active readers may still need their result, but it belongs to the old
        // generation. Do not join it, cache it or let it remove a newer load.
        loads.removeAll()
        for load in queue { load.finish(nil) }
        queue.removeAll()
    }

    func size(for source: String, session: URLSession = TalkSession.shared) async -> CGSize? {
        if let known = sizes[source] { return known }
        return await read(.shape, source, session)?.pixels
    }

    func image(for source: String, session: URLSession = TalkSession.shared,
               size: HermesImageSize = .init(CGSize(width: 220, height: 280), scale: 3)) async -> UIImage? {
        await picture(for: source, session: session, size: size)?.image
    }

    func picture(for source: String, session: URLSession = TalkSession.shared,
                 size: HermesImageSize) async -> Picture? {
        if let hit = cache[Key(source: source, size: size)] { return hit }
        return await read(.thumbnail(size), source, session)
    }

    /// Only the presented viewer owns the decoded original.
    func original(for source: String, session: URLSession = TalkSession.shared) async -> UIImage? {
        await read(.original, source, session)?.image
    }

    private func read(_ variant: Variant, _ source: String, _ session: URLSession) async -> Picture? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        let load = loads[source] ?? Load(source, session, generation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                load.readers[id] = Reader(variant: variant, continuation: continuation)
                if loads[source] == nil {
                    loads[source] = load
                    queue.append(load)
                }
                startNext()
            }
        } onCancel: {
            Task { @MainActor in
                guard let reader = load.readers.removeValue(forKey: id) else { return }
                reader.continuation.resume(returning: nil)
                if load.readers.isEmpty {
                    load.task?.cancel()
                    if self.loads[source] === load { self.loads[source] = nil }
                    self.queue.removeAll { $0 === load }
                }
            }
        }
    }

    /// Slots cover both transport and decoding. Viewer requests go first, then
    /// visible thumbnails, then header-only callers. Equal priority is FIFO.
    private func startNext() {
        while active < 4, !queue.isEmpty {
            let index = queue.firstIndex { $0.next == .original }
                ?? queue.firstIndex { $0.next != .shape } ?? 0
            let load = queue.remove(at: index)
            active += 1
            load.task = Task { await run(load) }
        }
    }

    private func run(_ load: Load) async {
        let source = load.source
        defer {
            load.finish(nil)
            if loads[source] === load { loads[source] = nil }
            active -= 1
            startNext()
        }
        guard !Task.isCancelled else { return }
        let data: Data
        if let kept = files[source], generation == load.generation {
            data = kept
        } else {
            guard let downloaded = await Self.data(for: source, session: load.session) else { return }
            data = downloaded
        }
        while let variant = load.next, !Task.isCancelled {
            let result = await Task.detached(priority: .userInitiated) {
                Self.decode(data, variant: variant)
            }.value
            guard !Task.isCancelled, !load.readers.isEmpty else { return }
            guard let result else {
                // Forget this version before resuming any failed reader. A retry
                // starts a fresh request even if this was originally a cache hit.
                if generation == load.generation {
                    files.removeValue(forKey: source)
                    sizes.removeValue(forKey: source)
                }
                return
            }
            if generation == load.generation {
                remember(result, source: source, variant: variant, data: data)
            }
            load.finish(result, for: variant)
        }
    }

    private func remember(_ result: Picture, source: String, variant: Variant, data: Data) {
        let length = source.utf8.count
        if let old = sizes[source], old != result.pixels { sizes.removeValue(forKey: source) }
        _ = sizes.get(source, cost: length + MemoryLayout<CGSize>.stride) { result.pixels }
        // A header alone says nothing about whether the pixels decode.
        guard let cg = result.image?.cgImage else { return }
        if !source.hasPrefix("data:") {
            _ = files.get(source, cost: length + data.count) { data }
        }
        if case .thumbnail(let size) = variant {
            let key = Key(source: source, size: size)
            _ = cache.get(key, cost: length + cg.bytesPerRow * cg.height) { result }
        }
    }

    nonisolated private static func data(for source: String, session: URLSession) async -> Data? {
        if source.hasPrefix("data:image/") { return embedded(source) }
        guard let url = URL(string: source), let scheme = url.scheme, ["http", "https"].contains(scheme) else { return nil }
        if TalkLaunch.measuring, let picture = await TalkScrollStubFixture.picture(for: url) { return picture }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let answer = try? await session.data(for: request),
              let http = answer.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return answer.0
    }

    /// The upright size in pixels from the header (EXIF 5 to 8 stand on their side).
    nonisolated static func pixelSize(_ data: Data) -> CGSize? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap { pixelSize($0) }
    }
    nonisolated private static func pixelSize(_ source: CGImageSource) -> CGSize? {
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
        return rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    nonisolated static func thumbnail(_ data: Data, size: HermesImageSize) -> UIImage? {
        decode(data, variant: .thumbnail(size))?.image
    }

    nonisolated private static func decode(_ data: Data, variant: Variant) -> Picture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let pixels = pixelSize(source) else { return nil }
        let image: UIImage
        switch variant {
        case .shape:
            return Picture(pixels: pixels, image: nil)
        case .original:
            // UIImage(data:) can be lazy. Require an actual decode before keeping its file.
            guard let original = UIImage(data: data)?.preparingForDisplay() else { return nil }
            image = original
        case .thumbnail(let size):
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size.limit(for: pixels),
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            image = UIImage(cgImage: cg)
        }
        return Picture(pixels: pixels, image: image)
    }

    nonisolated private static func embedded(_ source: String) -> Data? {
        guard source.hasPrefix("data:image/"), let comma = source.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(source[source.index(after: comma)...]))
    }
    nonisolated static func decode(dataURL: String) -> UIImage? {
        embedded(dataURL).flatMap { UIImage(data: $0) }
    }
}

/// Pictures the harness put inside its reply.
///
/// A reply that hands back a file arrives with the file as a markdown image whose
/// source is a data URL (the API server resolves a MEDIA path to one on the way
/// out). Drawn as a picture rather than shown as a wall of base64. A markdown
/// image that only names a path on the Mac is left in the words: nothing here
/// can fetch it, and a name is more honest than a broken frame.
enum HermesInlineImages {
    // Built per call: a Regex is not Sendable, so it cannot be a shared constant.
    private static var inline: Regex<(Substring, Substring)> {
        #/!\[[^\]]*\]\((data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+)\)/#
    }

    static func split(_ text: String) -> (text: String, images: [String]) {
        let pattern = inline
        let images = text.matches(of: pattern).map { String($0.output.1) }
        guard !images.isEmpty else { return (text, []) }
        // The blank lines that framed a lifted picture would otherwise stay as a gap.
        let remaining = text.replacing(pattern, with: "")
            .replacing(#/\n{3,}/#, with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (remaining, images)
    }
}

/// The pictures on a message, in the bubble's own shape: one picture at reading
/// size, several as a grid of squares. Any of them opens large on a tap.
struct HermesPictureGrid: View {
    let sources: [String]
    /// Mine sit on the right, the harness's on the left, like the words.
    var trailing = false

    private static let single = CGSize(width: 220, height: 280)
    private static let square: CGFloat = 108
    private static let gap: CGFloat = 6

    var body: some View {
        if sources.count == 1 {
            HermesPicture(source: sources[0], maxWidth: Self.single.width, maxHeight: Self.single.height).id(sources[0])
        } else {
            let columns = [GridItem(.fixed(Self.square), spacing: Self.gap), GridItem(.fixed(Self.square), spacing: Self.gap)]
            LazyVGrid(columns: columns, alignment: trailing ? .trailing : .leading, spacing: Self.gap) {
                ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
                    HermesPicture(source: source, maxWidth: Self.square, maxHeight: Self.square, fill: true).id(source)
                }
            }
            .frame(width: Self.square * 2 + Self.gap)
        }
    }
}

/// Keep the last aspect ratio when the row leaves the screen; only visible
/// rows hold decoded pixels. A revisit can reserve space before the task runs.
struct HermesPicture: View {
    let source: String
    var maxWidth: CGFloat = 220
    var maxHeight: CGFloat = 280
    var fill = false
    var talk = false
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?
    @State private var measured: CGSize?
    @State private var visible = false
    @State private var missing = false
    @State private var enlarged = false
    @State private var attempt = 0

    private var box: CGSize { CGSize(width: maxWidth, height: maxHeight) }
    private var size: HermesImageSize { .init(box, scale: scale, fill: fill) }
    private var reserved: CGSize {
        if fill { return box }
        if talk { return measured.map { HermesImageSize.fit($0, in: box) } ?? box }
        return HermesImageSize.fit(measured ?? HermesImageLoader.shared.knownSize(for: source), in: box)
    }
    private var picture: some View {
        Group {
            if let image, fill {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: maxWidth, height: maxHeight).clipped()
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(width: reserved.width, height: reserved.height)
            } else {
                RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12))
                    .frame(width: reserved.width, height: reserved.height)
                    .overlay {
                        if missing && fill && !talk {
                            Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                        } else if missing { Label("再読み込み", systemImage: "photo.badge.exclamationmark") }
                        else if visible { ProgressView() }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
    var body: some View {
        Group {
            if talk {
                Button {
                    if image != nil { enlarged = true }
                    else if missing { attempt += 1 }
                } label: { picture }
                .buttonStyle(.plain)
                .accessibilityLabel(missing ? "画像を再読み込み" : image == nil ? "画像を読み込み中" : "添付画像を拡大")
                .accessibilityValue(image != nil ? "読み込み済み" : missing ? "読み込み失敗" : "読み込み中")
                .accessibilityIdentifier("talk.image")
                // Talk events contain paths only. Reserve the same space across
                // late headers, redraws, retries and eviction. Keep the picture
                // right-aligned at its original fitted size inside that space.
                .frame(width: maxWidth, height: maxHeight, alignment: .trailing)
            } else {
                Button {
                    switch HermesPictureAction.tap(loaded: image != nil, missing: missing) {
                    case .enlarge: enlarged = true
                    case .retry: attempt += 1
                    case .none: break
                    }
                } label: { picture }
                .buttonStyle(.plain)
                .disabled(!missing && image == nil)
                .accessibilityLabel(missing ? "画像を再読み込み" : image == nil ? "画像を読み込み中" : "添付画像を拡大")
                .accessibilityIdentifier("hermes.image")
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: Request(size: size, active: visible || enlarged, attempt: attempt)) {
            guard visible || enlarged else { image = nil; return }
            missing = false
            let result = await HermesImageLoader.shared.picture(for: source, size: size)
            guard !Task.isCancelled else { return }
            if let result, !fill { measured = result.pixels }
            image = result?.image; missing = image == nil
        }
        .fullScreenCover(isPresented: $enlarged) {
            if let image { HermesPictureViewer(image: image, source: source, identifierPrefix: talk ? "talk" : "hermes") }
        }
    }
    private struct Request: Equatable { let size: HermesImageSize; let active: Bool; let attempt: Int }
}

enum HermesPictureAction {
    case enlarge, retry, none
    static func tap(loaded: Bool, missing: Bool) -> Self {
        loaded ? .enlarge : missing ? .retry : .none
    }
}

struct HermesPicturePan {
    static func offset(_ proposed: CGSize, image: CGSize, box: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1 else { return .zero }
        let size = HermesImageSize.fit(image, in: box)
        let x = max(0, (size.width * scale - box.width) / 2)
        let y = max(0, (size.height * scale - box.height) / 2)
        return CGSize(width: min(x, max(-x, proposed.width)), height: min(y, max(-y, proposed.height)))
    }
}

/// One picture, large, on its own: pinch to zoom, double-tap to toggle, a button
/// to come back.
struct HermesPictureViewer: View {
    let image: UIImage
    let source: String
    @State private var original: UIImage?
    @State private var failed = false
    @State private var attempt = 0
    var identifierPrefix = "hermes"
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var settled: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var drag: CGSize = .zero

    private func offset(_ delta: CGSize, in box: CGSize) -> CGSize {
        let proposed = CGSize(width: pan.width + delta.width, height: pan.height + delta.height)
        return HermesPicturePan.offset(proposed, image: (original ?? image).size, box: box, scale: scale)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            GeometryReader { geometry in
                Image(uiImage: original ?? image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset(drag, in: geometry.size))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(MagnifyGesture()
                        .onChanged { value in scale = min(4, max(1, settled * value.magnification)) }
                        .onEnded { _ in
                            settled = scale
                            pan = offset(.zero, in: geometry.size)
                        })
                    .simultaneousGesture(DragGesture()
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in pan = offset(value.translation, in: geometry.size) })
                    .onTapGesture(count: 2) {
                        settled = settled > 1 ? 1 : 2.5
                        withAnimation(.easeOut(duration: 0.2)) { scale = settled; pan = .zero }
                    }
                    .accessibilityLabel("画像")
                    .accessibilityIdentifier("\(identifierPrefix).image.large")
            }
            // Keep Talk's original fit, with zoom free to extend past the safe area.
            // In a harness room only the picture takes the full screen.
            .ignoresSafeArea(.container, edges: identifierPrefix == "talk" ? [] : .all)
            Button("閉じる") { dismiss() }
                .font(PocketType.text)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding()
                .accessibilityIdentifier("\(identifierPrefix).image.close")
        }
        .overlay(alignment: .bottom) { if original == nil { originalState } }
        .preferredColorScheme(.dark)
        .task(id: attempt) {
            failed = false
            // No source: the picture given is the original (a draft's attachment, 2026-12-14).
            guard !source.isEmpty else { original = image; return }
            let read = await HermesImageLoader.shared.original(for: source)
            guard !Task.isCancelled else { return }
            original = read; failed = read == nil
        }
    }
}

extension HermesPictureViewer {
    /// Until the original arrives the preview is shown, which is soft when zoomed.
    /// Say so, and when it could not be read, offer to read it again rather than
    /// leave a blurry picture that looks final.
    @ViewBuilder fileprivate var originalState: some View {
        Group {
            if failed {
                Button { attempt += 1 } label: {
                    Label("元の画質を再読み込み", systemImage: "arrow.clockwise")
                }
                .accessibilityValue("読み込み失敗")
            } else {
                HStack(spacing: 8) { ProgressView(); Text("元の画質を読み込み中") }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue("読み込み中")
            }
        }
        .font(PocketType.text)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 24)
        .accessibilityIdentifier("\(identifierPrefix).image.original")
    }
}

/// What is attached, before it is sent: the pictures themselves, each with its
/// own remove, and one control that drops them all. "画像 N 枚" said how many and
/// showed none (2026-09-16).
struct HermesAttachmentStrip: View {
    @Binding var attachments: [String]

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(attachments.enumerated()), id: \.offset) { index, source in
                        ZStack(alignment: .topTrailing) {
                            HermesThumbnail(source: source)
                            Button {
                                if attachments.indices.contains(index) { attachments.remove(at: index) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.65))
                            }
                            .offset(x: 6, y: -6)
                            .accessibilityLabel("この画像を外す")
                            .accessibilityIdentifier("hermes.attach.remove")
                        }
                        .padding(.top, 6).padding(.trailing, 6)
                    }
                }
            }
            Button("外す") { attachments = [] }
                .font(PocketType.small)
                .accessibilityIdentifier("hermes.attach.clear")
        }
    }
}

/// A picture about to be sent, at strip size. Decoded through the loader, so
/// the composer re-rendering on every keystroke does not decode it again.
private struct HermesThumbnail: View {
    let source: String
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityLabel("付けた画像")
        .accessibilityIdentifier("hermes.attach.thumb")
        .task(id: source) {
            let size = HermesImageSize(CGSize(width: 56, height: 56), scale: scale, fill: true)
            let thumbnail = await HermesImageLoader.shared.image(for: source, size: size)
            if !Task.isCancelled { image = thumbnail }
        }
    }
}
