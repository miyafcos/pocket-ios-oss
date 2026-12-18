import Foundation
import CryptoKit
import Observation
import UIKit
import SwiftUI

struct DocViewerTarget: Hashable, Sendable, Identifiable {
    var base: String
    var path: String
    var meta: FileMeta
    var initialHeading:String?
    var id: String { base + "|" + path }
    var title: String { FileOpen.name(path) }
    var kind: FileOpen.Kind { FileOpen.Kind.named(meta.kind) }
    var url: URL? { FileOpen.contentURL(base: base, path: path) }
    var webURL: URL? {
        guard kind == .html, let raw = meta.hubUrl, !DocText.secretFile(path),
              let parts = URLComponents(string:raw), let scheme = parts.scheme?.lowercased(),
              ["http","https"].contains(scheme), parts.host?.isEmpty == false else { return nil }
        // The PC may match just the filename outside its mirror. Compare
        // the entire shelf path, splitting before decoding each component.
        let source = path.replacingOccurrences(of:"\\",with:"/").components(separatedBy:"/")
        let shelf = parts.percentEncodedPath.components(separatedBy:"/").dropFirst()
        guard !shelf.isEmpty, shelf.count <= source.count,
              !source.contains("."), !source.contains(".."),
              zip(source.suffix(shelf.count),shelf).allSatisfy({ !$0.0.isEmpty && $0.0 == $0.1.removingPercentEncoding })
        else { return nil }
        return parts.url
    }
    var reference: DocumentAskReference? { url.map { .file(path: path, url: $0) } }
}
enum DocViewerCacheIdentity {
    static func key(target:DocViewerTarget,bytes:Data)->DocMarkdownCache.Key {
        var identity = target.base + "|" + target.path
        if target.meta.mtime == nil {
            identity += "|sha256:" + SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
        }
        return .init(path:identity,size:target.meta.size ?? bytes.count,mtime:target.meta.mtime ?? 0)
    }
}
enum DocViewerTransfer {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90; config.timeoutIntervalForResource = 180
        if PocketStub.active { config.protocolClasses = [SkillShelfFileStubProtocol.self, PocketStubProtocol.self] }
        return URLSession(configuration: config)
    }()
    static func get(_ url: URL, using transfer:URLSession = session) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transfer.data(for: PocketDevice.request(URLRequest(url: url)))
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        return (data, response)
    }
    static func save(_ data: Data, name: String) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-viewer/" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(FileOpen.name(name))
            try data.write(to: target, options: .atomic); return target
        }.value
    }
    static func removeTemporaryShare(_ url: URL) async {
        await Task.detached(priority: .utility) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("pocket-viewer", isDirectory: true).standardizedFileURL
            let folder = url.deletingLastPathComponent().standardizedFileURL
            // Only files created by save(), inside this app's UUID directory.
            guard folder.deletingLastPathComponent() == directory,
                  UUID(uuidString:folder.lastPathComponent) != nil,
                  url.standardizedFileURL.deletingLastPathComponent() == folder else { return }
            try? FileManager.default.removeItem(at:url)
            if (try? FileManager.default.contentsOfDirectory(atPath:folder.path).isEmpty) == true {
                try? FileManager.default.removeItem(at:folder)
            }
        }.value
    }

}
// A Quick Look coordinator can outlive its SwiftUI view. The last owner
// releases just this preview, independently of any activity-sheet copy.
final class DocViewerPreview:Sendable {
    let url:URL
    init(_ url:URL) { self.url = url }
    deinit {
        let file = url
        Task { await DocViewerTransfer.removeTemporaryShare(file) }
    }
}
@MainActor @Observable final class DocViewerModel {
    let target: DocViewerTarget
    private(set) var markdown: DocMarkdownDocument?
    private(set) var text: String?
    private(set) var lines: [CodeViewerLine] = []
    private(set) var data: Data?
    private(set) var preview:DocViewerPreview?
    var localURL:URL? { preview?.url }
    private(set) var failure: String?
    private(set) var truncated = false
    let masked:Bool
    private(set) var redacted = false
    var protectionNotice:String? {
        guard masked else { return nil }
        return redacted ? "鍵らしいので伏せています" : "鍵らしい名前のため共有できません。"
    }
    var canShare:Bool { !masked && data != nil }
    private(set) var loading = false
    @ObservationIgnored private var preparationPending = false
    @ObservationIgnored private var waiting:[CheckedContinuation<Void,Never>] = []
    private(set) var cannotDecode = false
    init(_ target: DocViewerTarget) { self.target = target; masked = DocText.secretFile(target.path) }
    func loadIfNeeded(using transfer:URLSession = DocViewerTransfer.session) async {
        guard target.webURL == nil, loading || data == nil || preparationPending else { return }
        await load(using:transfer)
    }
    func load(using transfer:URLSession = DocViewerTransfer.session) async {
        // Skill pages refresh on a later visit, but overlapping appearances
        // share the in-flight work and resume any interrupted preparation.
        while loading {
            await withCheckedContinuation { waiting.append($0) }
            guard !Task.isCancelled, data == nil || preparationPending else { return }
        }
        guard !Task.isCancelled else { return }
        loading = true; failure = nil
        defer {
            loading = false
            for waiter in waiting { waiter.resume() }
            waiting.removeAll()
        }
        do {
            let bytes:Data
            if preparationPending, let data { bytes = data }
            else {
                guard let url = target.url else { throw ClientError.invalidResponse }
                let (received, response) = try await DocViewerTransfer.get(url,using:transfer)
                guard response.statusCode == 200 else { failure = FileFault.message(received, status: response.statusCode); return }
                guard received.count <= FileOpen.sizeLimit else { failure = "大きすぎて開けません（上限 \(FileOpen.size(FileOpen.sizeLimit))）。"; return }
                preview = nil; cannotDecode = false; redacted = false
                bytes = received; data = received
            }
            if target.kind == .markdown { DocViewerMetrics.shared.received() }
            if [.markdown,.text,.html].contains(target.kind) || (target.kind == .binary && DocText.textExtensions.contains(DocText.suffix(target.path)) && bytes.count <= 2 * 1024 * 1024) {
                let path = target.path, masked = self.masked
                let prepared = await Task.detached(priority: .userInitiated) { () -> (text:String?, truncated:Bool, redacted:Bool) in
                    guard let source = DocText.decode(bytes) else { return (nil,false,false) }
                    let preview = masked ? DocText.maskPreviewSecrets(source) : source
                    let limited = DocText.limited(preview)
                    let changed = masked && preview != source && (!limited.truncated || limited.text != DocText.limited(source).text)
                    return (limited.text, limited.truncated, changed)
                }.value
                guard !Task.isCancelled else { preparationPending = true; return }
                preparationPending = false; truncated = prepared.truncated; redacted = prepared.redacted
                guard let source = prepared.text else {
                    cannotDecode = true; failure = "文字として読めませんでした"
                    if !masked { preview = DocViewerPreview(try await DocViewerTransfer.save(bytes,name:target.title)) }
                    return
                }
                text = source
                if target.kind == .markdown {
                    let target = self.target
                    let key = await Task.detached(priority:.userInitiated) { DocViewerCacheIdentity.key(target:target,bytes:bytes) }.value
                    markdown = await DocMarkdownCache.shared.document(source: source, key: key)
                } else if target.kind != .html {
                    lines = await Task.detached(priority: .userInitiated) { CodeViewerSyntax.lines(source, extension: DocText.suffix(path)) }.value
                }
            } else if masked && target.kind == .binary { failure = FileFault.protectedBinary }
            else if target.kind != .image && target.kind != .pdf {
                preview = DocViewerPreview(try await DocViewerTransfer.save(bytes,name:target.title))
            }
        } catch {
            if !Task.isCancelled { failure = "読めませんでした。" + error.localizedDescription }
        }
    }
    func formatJSON(_ enabled: Bool) async {
        guard let text else { return }
        let suffix = DocText.suffix(target.path)
        lines = await Task.detached(priority: .userInitiated) {
            CodeViewerSyntax.lines(enabled ? (CodeViewerSyntax.formattedJSON(text) ?? text) : text, extension: suffix)
        }.value
    }
    func share() async throws -> URL {
        guard canShare, let data else { throw ClientError.invalidResponse }
        // Keep the QuickLook preview's file alive; each share owns its own copy.
        return try await DocViewerTransfer.save(data,name:target.title)
    }
}
@MainActor @Observable final class DocViewerMetrics {
    static let shared = DocViewerMetrics()
    private var started = ProcessInfo.processInfo.systemUptime
    private var arrived = ProcessInfo.processInfo.systemUptime
    private(set) var contentMS = -1.0; private(set) var headMS = -1.0; private(set) var bodyMS = -1.0; private(set) var totalMS = -1.0; private(set) var stalls = 0
    private(set) var operation = ""
    private var watches: [UUID:MainStallWatch] = [:]
    private(set) var stallValues:[Double] = []
    func begin(_ operation: String) { self.operation = operation; started = ProcessInfo.processInfo.systemUptime; headMS = -1; contentMS = -1; bodyMS = -1; totalMS = -1; stalls = 0; stallValues = [] }
    func received() { arrived = ProcessInfo.processInfo.systemUptime }
    func painted(_ kind: String) {
        guard SkillShelfStubFixture.active, TalkLaunch.evidenceFlag("-PocketMeasure") else { return }
        let at = ProcessInfo.processInfo.systemUptime
        if kind == "head", headMS < 0 { headMS = (at - started) * 1000 }
        if kind == "content", contentMS < 0 { contentMS = (at - arrived) * 1000 }
        if kind == "body", bodyMS < 0 { bodyMS = (at - arrived) * 1000; totalMS = (at - started) * 1000 }
        print("SKILLREAD_PERF \(debug)")
    }
    var debug: String { "operation=\(operation) head=\(headMS) content=\(contentMS) body=\(bodyMS) total=\(totalMS) stalls=\(stalls) watching=\(watches.count) stallMS=\(stallValues.map { String(Int($0)) }.joined(separator:","))" }
    func startWatch(owner:UUID) {
        guard SkillShelfStubFixture.active, TalkLaunch.evidenceFlag("-PocketMeasure") else { return }
        watches[owner]?.stop()
        let watch = MainStallWatch(minimumDelay: 0.1, record: { [weak self] ms in
            Task { @MainActor in self?.stalls += 1; self?.stallValues.append(ms); print("SKILLREAD_STALL ms=\(ms)") }
        }); watches[owner] = watch; watch.start()
    }
    func stopWatch(owner:UUID) { watches.removeValue(forKey:owner)?.stop() }
}
struct DocViewerPaintProbe: UIViewRepresentable {
    var kind: String
    func makeUIView(context: Context) -> Probe { Probe(kind) }
    func updateUIView(_ uiView: Probe, context: Context) {}
    final class Probe: UIView {
        let kind: String; private var link: CADisplayLink?; private var frames = 0
        init(_ kind: String) { self.kind = kind; super.init(frame: .zero); isUserInteractionEnabled = false; isAccessibilityElement = false }
        required init?(coder: NSCoder) { fatalError() }
        override func didMoveToWindow() {
            super.didMoveToWindow(); link?.invalidate(); link = nil
            guard window != nil else { return }
            link = CADisplayLink(target: self, selector: #selector(tick)); link?.add(to: .main,forMode: .common)
        }
        @objc private func tick() {
            guard let window, !bounds.isEmpty, window.bounds.intersects(convert(bounds,to:window)) else { return }
            frames += 1
            if frames >= 2 { DocViewerMetrics.shared.painted(kind); link?.invalidate(); link = nil }
        }
    }
}

@MainActor enum DocViewerMetadata {
    private static var targets: [URL: DocViewerTarget] = [:]
    private static var order: [URL] = []
    static func record(_ target: DocViewerTarget) {
        guard let url = target.url else { return }
        if targets[url] == nil { order.append(url) }
        targets[url] = target
        while order.count > 128 { targets[order.removeFirst()] = nil }
    }
    static func target(_ url: URL) -> DocViewerTarget? { targets[url] }
}
