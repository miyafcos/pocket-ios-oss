import Foundation
import Observation
import CoreGraphics

struct DeskTab: Decodable, Sendable, Identifiable {
    var row: SessionRow
    var activity: String?
    var attention: String?
    var health: String?
    var id: String { row.tabId ?? "" }

    init(row: SessionRow, activity: String? = nil, attention: String? = nil, health: String? = nil) {
        self.row = row; self.activity = activity; self.attention = attention; self.health = health
    }
    private enum CodingKeys: String, CodingKey { case activity, attention, health }
    init(from decoder: Decoder) throws {
        row = try SessionRow(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        activity = try values.decodeIfPresent(String.self, forKey: .activity)
        attention = try values.decodeIfPresent(String.self, forKey: .attention)
        health = try values.decodeIfPresent(String.self, forKey: .health)
    }
}

struct DeskWorkspaceSummary: Decodable, Sendable, Identifiable {
    var id: String
    var name: String
    var windowLabel: String?
    var pcActive: Bool
    var working: Int
    var waiting: Int
    var done: Int
    var tabs: Int
}

struct DeskColumn: Decodable, Sendable {
    var width: Double
    var rows: [DeskPlacement]
}
struct DeskPlacement: Decodable, Sendable {
    var paneId: String
    var height: Double
}
struct DeskPane: Decodable, Sendable, Identifiable {
    var id: String
    var activeTabId: String?
    var pcFocused: Bool
    var tabs: [DeskTab]
    var screen: DeskSnapshot?
    var activeTab: DeskTab? { tabs.first { $0.id == activeTabId } ?? tabs.first }
}
struct DeskWorkspace: Decodable, Sendable, Identifiable {
    var id: String
    var name: String
    var windowLabel: String?
    var layoutExact: Bool
    var zoomedPaneId: String?
    var columns: [DeskColumn]
    var panes: [DeskPane]
}
struct DeskPayload: Decodable, Sendable {
    var generatedAt: Double
    var mycmuxConnected: Bool
    var feedConnected: Bool
    var screenKind: String
    var pcActiveWorkspaceId: String?
    var workspaces: [DeskWorkspaceSummary]
    var workspace: DeskWorkspace?
    var zoom: DeskSnapshot?
}

enum DeskColor: Decodable, Equatable, Sendable {
    case indexed(Int), rgb(String)
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let index = try? value.decode(Int.self), (0...255).contains(index) { self = .indexed(index) }
        else { self = .rgb(try value.decode(String.self)) }
    }
}
struct DeskRun: Decodable, Equatable, Sendable {
    var col: Int
    var width: Int
    var text: String
    var fg: DeskColor?
    var bg: DeskColor?
    var flags: Int

    init(col: Int, width: Int, text: String, fg: DeskColor? = nil, bg: DeskColor? = nil, flags: Int = 0) {
        self.col = col; self.width = width; self.text = text; self.fg = fg; self.bg = bg; self.flags = flags
    }
    init(from decoder: Decoder) throws {
        var values = try decoder.unkeyedContainer()
        col = try values.decode(Int.self); width = try values.decode(Int.self)
        text = try values.decode(String.self)
        fg = try values.decodeIfPresent(DeskColor.self); bg = try values.decodeIfPresent(DeskColor.self)
        flags = try values.decode(Int.self)
        guard col >= 0, width == 1 || width == 2, values.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: values, debugDescription: "Invalid terminal run")
        }
    }
}
struct DeskCursor: Decodable, Equatable, Sendable {
    var col: Int
    var row: Int
    var visible: Bool
}
struct DeskTheme: Decodable, Equatable, Sendable {
    var foreground: String
    var background: String
    var cursor: String
    var palette: [String]
    static let fallback = DeskTheme(foreground: "#d4d4d4", background: "#1e1e1e", cursor: "#ffffff", palette: [])
}
enum DeskLines: Decodable, Equatable, Sendable {
    case cells([[DeskRun]]), text([String])
    init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer()
        if let cells = try? values.decode([[DeskRun]].self) { self = .cells(cells) }
        else { self = .text(try values.decode([String].self)) }
    }
}
struct DeskSnapshot: Decodable, Equatable, Sendable {
    var tabId: String
    var rev: String
    var changed: Bool
    var stale: Bool
    var kind: String
    var reason: String?
    var cols: Int?
    var rows: Int?
    var cursor: DeskCursor?
    var atBottom: Bool?
    var alternateScreen: Bool?
    var scrollbackLines: Int?
    var theme: DeskTheme?
    var lines: DeskLines?
    var image = false

    var hasBody: Bool { kind == "none" || lines != nil }
    /// The server deferred this frame under its read limit and has not read it yet.
    var isWaitingForFirstRead: Bool { kind == "none" && reason == nil }
    func merging(_ previous: DeskSnapshot?) -> DeskSnapshot {
        guard !changed, let previous, previous.rev == rev, previous.kind == kind else { return self }
        var result = previous
        result.changed = false; result.stale = stale; result.reason = reason; result.image = image
        return result
    }
}

extension DeskSnapshot {
    private enum CodingKeys: String, CodingKey {
        case tabId, rev, changed, stale, kind, reason, cols, rows, cursor, atBottom
        case alternateScreen, scrollbackLines, theme, lines, image
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tabId = try values.decode(String.self, forKey: .tabId)
        rev = try values.decode(String.self, forKey: .rev)
        changed = try values.decode(Bool.self, forKey: .changed)
        stale = try values.decode(Bool.self, forKey: .stale)
        kind = try values.decode(String.self, forKey: .kind)
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        cols = try values.decodeIfPresent(Int.self, forKey: .cols)
        rows = try values.decodeIfPresent(Int.self, forKey: .rows)
        cursor = try values.decodeIfPresent(DeskCursor.self, forKey: .cursor)
        atBottom = try values.decodeIfPresent(Bool.self, forKey: .atBottom)
        alternateScreen = try values.decodeIfPresent(Bool.self, forKey: .alternateScreen)
        scrollbackLines = try values.decodeIfPresent(Int.self, forKey: .scrollbackLines)
        theme = try values.decodeIfPresent(DeskTheme.self, forKey: .theme)
        lines = try values.decodeIfPresent(DeskLines.self, forKey: .lines)
        image = try values.decodeIfPresent(Bool.self, forKey: .image) ?? false
    }

}

enum DeskSeatState: Equatable, Sendable {
    case unknown, notStarted, noProcess, limited, error, waiting, review, working, quiet, idle

    static func resolve(_ tab: DeskTab?, connected: Bool, now: Double) -> Self {
        guard connected, let tab else { return .unknown }
        let row = tab.row
        if row.lifecycle == "declared" { return .notStarted }
        if SessionSeatFacts.hasNoProcess(row) { return .noProcess }
        if tab.attention == "rate_limited" { return .limited }
        if tab.attention == "error" { return .error }
        // A stale feed must never fall back to a historical overview status.
        guard row.uiState != nil else { return .unknown }
        switch SessionSeatFacts.canonicalState(row) {
        case .waiting: return .waiting
        case .review: return .review
        case .working:
            guard let output = Situation.situationTime(row), now - output <= 20_000 else { return .quiet }
            return .working
        case .idle: return .idle
        default: return .unknown
        }
    }
    var label: String {
        switch self {
        case .unknown: "不明"
        case .notStarted: "未起動"
        case .noProcess: "プロセスなし"
        case .limited: "枠切れ"
        case .error: "エラー"
        case .waiting: "待ち"
        case .review: "確認待ち"
        case .working: "動いている"
        case .quiet: "出力なし"
        case .idle: "手が空いている"
        }
    }
    var bodyOpacity: Double { self == .unknown ? 0.5 : self == .idle ? 0.72 : 1 }
    static func elapsed(_ tab: DeskTab?, now: Double, quiet: Bool = false) -> String {
        guard let row = tab?.row, let output = Situation.situationTime(row) else { return quiet ? "出力時刻不明" : "" }
        let seconds = Int(max(0, (now - output) / 1000))
        if quiet { return "\(seconds / 60) 分出力なし" }
        return seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分"
    }
}

struct DeskPaneFrame: Identifiable, Sendable {
    var pane: DeskPane
    var rect: CGRect
    var id: String { pane.id }
}
enum DeskLayout {
    static func frames(_ workspace: DeskWorkspace, size: CGSize) -> [DeskPaneFrame] {
        if let zoomed = workspace.panes.first(where: { $0.id == workspace.zoomedPaneId }) {
            return [DeskPaneFrame(pane: zoomed, rect: CGRect(origin: .zero, size: size))]
        }
        var columns = workspace.columns
        let placed = Set(columns.flatMap(\.rows).map(\.paneId))
        let fallbackWidth = columns.isEmpty ? 1 : columns.reduce(0) { $0 + weight($1.width) } / Double(columns.count)
        for pane in workspace.panes where !placed.contains(pane.id) {
            columns.append(DeskColumn(width: max(0.01, fallbackWidth),
                                      rows: [DeskPlacement(paneId: pane.id, height: 1)]))
        }
        let total = columns.reduce(0) { $0 + weight($1.width) }
        guard total > 0 else { return [] }
        var x: CGFloat = 0
        var result: [DeskPaneFrame] = []
        for column in columns where weight(column.width) > 0 {
            let width = size.width * weight(column.width) / total
            let heightTotal = column.rows.reduce(0) { $0 + weight($1.height) }
            var y: CGFloat = 0
            for row in column.rows where heightTotal > 0 && weight(row.height) > 0 {
                let height = size.height * weight(row.height) / heightTotal
                if let pane = workspace.panes.first(where: { $0.id == row.paneId }) {
                    result.append(DeskPaneFrame(pane: pane, rect: CGRect(x: x, y: y, width: width, height: height)))
                }
                y += height
            }
            x += width
        }
        return result
    }
    private static func weight(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
}

@MainActor @Observable
final class DeskModel {
    let base: String
    let renderer = DeskTerminalRenderer()
    let images: DeskImageLoader
    private(set) var payload: DeskPayload?
    private(set) var screens: [String: DeskSnapshot] = [:]
    private(set) var followsPC = true
    private(set) var selectedWorkspaceID: String?
    private(set) var zoomPaneID: String?
    private(set) var zoomTabID: String?
    private(set) var lastSuccess: Date?
    private(set) var unsupported = false
    private(set) var failures = 0
    private(set) var requestKey = 0
    private(set) var closed = false
    @ObservationIgnored private let client: DeskClient
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var etagScope: String?
    @ObservationIgnored private var clockOffset: Double = 0

    init(base: String, client: DeskClient = DeskClient(), images: DeskImageLoader? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.base = base; self.client = client; clock = now
        self.images = images ?? DeskImageLoader(base: base, client: client)
    }
    var workspace: DeskWorkspace? { payload?.workspace }
    var zoomPane: DeskPane? { workspace?.panes.first { $0.id == zoomPaneID } }
    var zoomTab: DeskTab? { zoomPane?.tabs.first { $0.id == zoomTabID } }
    var zoomDestination: Destination? { zoomTab.flatMap { Destination.tab($0.row) } }
    var zoomScreen: DeskSnapshot? { payload?.zoom?.tabId == zoomTabID ? payload?.zoom : nil }
    var retryDelay: Double { failures <= 1 ? 1.5 : failures == 2 ? 3 : 6 }
    func serverNow(_ date: Date) -> Double { date.timeIntervalSince1970 * 1000 + clockOffset }
    func connected(at date: Date) -> Bool {
        guard let payload, let lastSuccess, !unsupported, !closed else { return false }
        return payload.mycmuxConnected && payload.feedConnected && date.timeIntervalSince(lastSuccess) < 6
    }
    func state(_ tab: DeskTab?, at date: Date) -> DeskSeatState {
        DeskSeatState.resolve(tab, connected: connected(at: date), now: serverNow(date))
    }

    func selectWorkspace(_ id: String) {
        let follow = id == payload?.pcActiveWorkspaceId
        let target = follow ? nil : id
        guard selectedWorkspaceID != target || followsPC != follow || workspace?.id != id else { return }
        followsPC = follow; selectedWorkspaceID = target
        discardWorkspace()
    }
    func swipe(_ direction: Int) {
        guard let workspaces = payload?.workspaces, !workspaces.isEmpty,
              let index = workspaces.firstIndex(where: { $0.id == workspace?.id }) else { return }
        let next = index + direction
        guard workspaces.indices.contains(next) else { return }
        selectWorkspace(workspaces[next].id)
    }
    func openZoom(_ pane: DeskPane) {
        zoomPaneID = pane.id; zoomTabID = pane.activeTab?.id
        requestImages()
        invalidateRequest()
    }
    func selectZoomTab(_ tab: DeskTab) {
        guard zoomPane?.tabs.contains(where: { $0.id == tab.id }) == true else { return }
        zoomTabID = tab.id; payload?.zoom = nil
        requestImages()
        invalidateRequest()
    }
    func closeZoom() {
        zoomPaneID = nil; zoomTabID = nil; payload?.zoom = nil
        // The zoom endpoint may include scrollback. Require a fresh grid body.
        screens = screens.filter { $0.value.scrollbackLines == 0 || $0.value.scrollbackLines == nil }
        requestImages()
        invalidateRequest()
    }
    private func invalidateRequest() { requestKey += 1; etag = nil; etagScope = nil }
    private func discardWorkspace() {
        images.removeAll()
        screens.removeAll(); payload?.workspace = nil; payload?.zoom = nil
        zoomPaneID = nil; zoomTabID = nil; failures = 0
        invalidateRequest()
        Task { await renderer.removeAll() }
    }
    func close() {
        images.removeAll()
        closed = true; invalidateRequest()
        payload = nil; screens.removeAll(); lastSuccess = nil
        zoomPaneID = nil; zoomTabID = nil
        Task { await renderer.removeAll() }
    }

    /// Body retention is scoped to the current workspace; unchanged metadata
    /// only reuses a body with the identical revision and kind.
    func receive(_ value: DeskPayload, at date: Date) {
        let switched = workspace?.id != nil && workspace?.id != value.workspace?.id
        if switched {
            images.removeAll()
            screens.removeAll(); zoomPaneID = nil; zoomTabID = nil
            Task { await renderer.removeAll() }
        }
        var next = value
        var retained: [String: DeskSnapshot] = [:]
        if var workspace = next.workspace {
            for index in workspace.panes.indices {
                if let incoming = workspace.panes[index].screen {
                    let merged = incoming.merging(screens[incoming.tabId])
                    workspace.panes[index].screen = merged
                    if merged.hasBody { retained[incoming.tabId] = merged }
                }
            }
            next.workspace = workspace
        }
        if let incoming = next.zoom, incoming.tabId == zoomTabID {
            let merged = incoming.merging(screens[incoming.tabId])
            next.zoom = merged
            if merged.hasBody { retained[incoming.tabId] = merged }
        } else { next.zoom = nil }
        screens = retained; payload = next
        if let pane = zoomPane, !pane.tabs.contains(where: { $0.id == zoomTabID }) { closeZoom() }
        if zoomPaneID != nil && zoomPane == nil { closeZoom() }
        clockOffset = value.generatedAt - date.timeIntervalSince1970 * 1000
        lastSuccess = date; failures = 0; unsupported = false
        requestImages()
    }
    private var sceneActive = true
    func sceneChanged(active: Bool) {
        DeskStubFixture.sceneChanged(active: active)
        guard sceneActive != active, !closed else { return }
        sceneActive = active
        if active { requestImages() }
        else { images.pauseTransfers() }
    }
    private func requestImages() {
        guard sceneActive else { return }
        let snapshots = (workspace?.panes.compactMap(\.screen) ?? []) + [zoomScreen].compactMap { $0 }
        if zoomPaneID != nil {
            if let screen = zoomScreen, images.usesImage(screen) {
                images.setVisibleSlots([DeskImageSlot(tabID: screen.tabId,
                                                      scale: images.zoomScale(tab: screen.tabId, revision: screen.rev))])
            } else { images.setVisibleSlots([]) }
        } else {
            let visible = workspace.map { DeskLayout.frames($0, size: CGSize(width: 1, height: 1)).compactMap(\.pane.screen) } ?? []
            images.setVisibleSlots(Set(visible.filter { images.usesImage($0) }.map { DeskImageSlot(tabID: $0.tabId, scale: .native) }))
        }
        images.retainTabs(Set(snapshots.map(\.tabId)).union([zoomTabID].compactMap { $0 }))
        if zoomPaneID != nil {
            if let screen = zoomScreen { images.request(screen, scale: images.zoomScale(tab: screen.tabId, revision: screen.rev)) }
        } else if let workspace {
            for screen in DeskLayout.frames(workspace, size: CGSize(width: 1, height: 1)).compactMap(\.pane.screen) {
                images.request(screen, scale: .native)
            }
        }
    }
    func failed(status: Int? = nil) { failures += 1; if status == 404 { unsupported = true } }

    func refresh() async {
        guard sceneActive, !closed else { return }
        let token = requestKey
        let have = Dictionary(uniqueKeysWithValues: screens.values.filter(\.hasBody).sorted { $0.tabId < $1.tabId }
            .prefix(40).map { ($0.tabId, $0.rev) })
        let scope = DeskClient.scope(workspace: selectedWorkspaceID, zoom: zoomTabID, have: have)
        do {
            let response = try await client.read(base: base, workspace: selectedWorkspaceID, zoom: zoomTabID,
                                                 have: have, etag: scope == etagScope ? etag : nil)
            guard !Task.isCancelled, !closed, token == requestKey else { return }
            if let value = response.payload { receive(value, at: clock()) }
            else {
                guard payload != nil else { throw ClientError.invalidResponse }
                lastSuccess = clock(); failures = 0; unsupported = false
                requestImages()
            }
            etag = response.etag; etagScope = scope
            // If an unchanged revision arrived without its body, omit the next
            // conditional tag as well as have, so the server can repair it.
            if workspace?.panes.contains(where: { $0.screen?.hasBody == false }) == true
                || (zoomScreen != nil && zoomScreen?.hasBody == false) { etag = nil }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, !closed, token == requestKey else { return }
            failed(status: (error as? DeskHTTPError)?.status)
        }
    }
    func run() async {
        guard !PocketStore.isTesting || PocketStub.active else { return }
        while !Task.isCancelled && !closed {
            await refresh()
            do { try await Task.sleep(for: .seconds(retryDelay)) } catch { return }
        }
    }
}
