import Foundation
import SwiftUI

struct APIClient: Sendable {
    let baseURL: URL
    var session: URLSession

    init(base: String, session: URLSession? = nil) throws {
        self.session = session ?? PairingDryRun.apiSession(arguments: ProcessInfo.processInfo.arguments)
        guard var parts = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw ClientError.invalidBase
        }
        if !parts.path.hasSuffix("/") { parts.path += "/" }
        guard let url = parts.url else { throw ClientError.invalidBase }
        baseURL = url
    }

    // URLSession.data(for:) uses URLRequest's default GET; there is no write API.
    func get<T: Decodable & Sendable>(_ endpoint: String, as type: T.Type = T.self) async throws -> T {
        try await getWithBody(endpoint, as: type).value
    }
    /// The decoded value and the bytes it came from, for a caller that keeps a copy.
    func getWithBody<T: Decodable & Sendable>(_ endpoint: String, as type: T.Type = T.self) async throws -> (value: T, body: Data) {
        let (data, _) = try await response(endpoint)
        return (try JSONDecoder().decode(type, from: data), data)
    }
    func response(_ endpoint: String) async throws -> (Data, HTTPURLResponse) {
        guard let relative = URLComponents(string: endpoint), relative.scheme == nil, relative.host == nil else { throw ClientError.invalidResponse }
        var parts = URLComponents(url: baseURL.appendingPathComponent("api").appendingPathComponent(relative.path), resolvingAgainstBaseURL: false)!
        parts.queryItems = relative.queryItems
        guard let url = parts.url else { throw ClientError.invalidResponse }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        // hello is the one call whose redirects have to stay on the origin the QR
        // named, so it takes HelloRedirect where every other call takes the
        // metrics delegate. Both are URLSessionTaskDelegate; only one may be set.
        let delegate: URLSessionTaskDelegate = endpoint == "hello"
            ? HelloRedirect(expectedURL: request.url!) : PocketHTTPMetrics.shared
        if endpoint == "hello" || endpoint == "overview" { await MainActor.run { ConnectionMonitor.shared.winReadBegan() } }
        let (data, response) = try await session.data(for: PocketDevice.request(request), delegate: delegate)
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        if endpoint == "hello" || endpoint == "overview" { await MainActor.run { ConnectionMonitor.shared.winAnswered(status: response.statusCode) } }
        if endpoint == "hello" { try HelloRedirect.validateFinal(response.url, expected: request.url!) }
        guard (200..<300).contains(response.statusCode) else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if response.statusCode == 403, body?["error"] as? String == "notAllowed" {
                throw ClientError.notAllowed(login: (body?["you"] as? [String: Any])?["login"] as? String)
            }
            if endpoint.hasPrefix("talk/"),
               let server = ClientError.serverResponse(status: response.statusCode, data: data) {
                throw server
            }
            if response.statusCode == 503, body?["error"] as? String == "bridgeUnavailable" {
                throw ClientError.bridgeUnavailable
            }
            throw ClientError.http(response.statusCode)
        }
        return (data, response)
    }

    func webURL(_ destination: Destination) -> URL? {
        guard let fragment = destination.fragment else { return nil }
        var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        parts?.fragment = fragment
        return parts?.url
    }
}

enum ClientError: LocalizedError {
    case invalidBase, invalidResponse, notAllowed(login: String?), bridgeUnavailable, http(Int)
    case server(status: Int, error: String, reason: String?, message: String?, title: String?)

    static func serverResponse(status: Int, data: Data) -> ClientError? {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = body["error"] as? String else { return nil }
        return .server(status: status, error: error, reason: body["reason"] as? String,
                       message: body["message"] as? String, title: body["title"] as? String)
    }

    var errorDescription: String? {
        switch self {
        case .invalidBase: return "接続先は https:// で始まる基底 URL を入力してください。"
        case .notAllowed(let login):
            return "この PC は別のアカウントの端末を許可していません" +
                (login.flatMap { $0.isEmpty ? nil : "\nこの iPhone のログイン名: \($0)" } ?? "")
        case .bridgeUnavailable: return "PC で mycmux を起動してください"
        case .invalidResponse: return "サーバーの応答を確認できませんでした。"
        case .http(let code): return "サーバーが HTTP \(code) を返しました。"
        case .server(let status, let error, _, let message, _):
            if let message { return message }
            if error == "bridgeUnavailable" {
                return "PC の mycmux から、この席を読めませんでした。少し待ってから読み直します。"
            }
            if error == "seatEnded" { return "この席は終了しています。" }
            return "サーバーが HTTP \(status) を返しました。"
        }
    }
}

@MainActor @Observable
final class PocketStore {
    static let mirrorMissingReason = "Win につながりません。Mac mini の写しもまだありません"
    let motion: MotionSettings
    let machines: MachineStore
    let connection = PairingMonitor()
    var pairingCandidate: PairingCandidate?
    var pairingOpen = false
    var navigationPath: [Destination] = []
    var pairingAttempt = UUID()
    @ObservationIgnored private var helloWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var helloToken: UUID? {
        didSet {
            guard helloToken == nil else { return }
            let waiters = helloWaiters
            helloWaiters.removeAll()
            for waiter in waiters.values { waiter.resume() }
        }
    }
    private let session: URLSession?
    private let testingReads: Bool
    private var networkEnabled: Bool { !Self.isTesting || testingReads }
    private(set) var lines: [String: PreviewLine] = [:]
    private(set) var linesError: String?
    private(set) var mirrorAttempted = false
    private var linesGeneratedAt: String?
    private let mirrorState: @MainActor () -> ConnectionState
    var noMirrorReason: Bool { overview == nil && mirrorAttempted && MirrorPolicy.shouldRead(mirrorState()) }
    private(set) var activity = ActivityFeed()
    private(set) var activitySupported: Bool?
    private(set) var activityError: String?
    private(set) var activityLoadingMore = false
    private var activityBusy = false
    private var pendingOlderActivity: (last: ActivityEvent, page: ActivityPage)?
    private var roleOverrides: [String: SeatRole] = [:]
    private struct RoleMove {
        let token = UUID()
        var writer: Task<Void, Never>?
        var disagreed = false
    }
    private var roleRequests: [String: RoleMove] = [:]
    private var pendingOverviewRoles: [String: UUID] = [:]
    private(set) var roleError: String?
    private(set) var pendingSeatCloses: [String: PendingSeatClose] = [:]
    private(set) var seatCloseConfirmation: SeatCloseConfirmation?
    private(set) var seatCloseNotice: SeatCloseNotice?
    @ObservationIgnored private var visibleSeatCloseSources = Set<SeatCloseSource>()
    @ObservationIgnored private var visibleSeatCloseConfirmationSources = Set<SeatCloseSource>()
    private let seatCloseNow: @MainActor () -> Date
    private var pendingOverviewSeatCloses: [String: UUID] = [:]
    private var overviewRefreshAfterClose = false
    /// Names the phone has sent and the list does not show yet, by tab id. Held while the rename
    /// request is open; once it has ended, the first list read that started afterwards wins
    /// (the server resolves the PC's name in every row), or the list showing the same name releases it.
    private(set) var nameOverrides: [String: String] = [:]
    private var renameRequests: [String: UUID] = [:]
    /// Tabs whose rename request has ended: the next list read that starts from here releases the held name.
    private var renameSettledTabs = Set<String>()
    private var pendingOverviewReleasedNames = Set<String>()
    private var linesBusy = false
    private var listInteracting = false
    private var interactionNow: Double?
    private var pendingOverview: Overview?
    private var pendingLines: [String: PreviewLine]?
    private(set) var base: String
    private(set) var overview: Overview?
    private(set) var overviewError: String?
    // The list on screen came from the copy saved on the phone, not from the server.
    private(set) var overviewFromCache = false
    // What the list remembers between launches: pins and what has been read.
    private(set) var situation: SituationMemory
    private(set) var recent: RecentSeats
    // The poll's own retry count, so the banner can say why nothing is moving.
    private(set) var pollFailures = 0
    private(set) var lastUpdated: Date?
    private(set) var serverClockOffset: TimeInterval = 0
    func situationNow(_ date: Date = Date()) -> Double {
        if PocketStub.activityActive { return ActivityStubFixture.now }
        return (date.timeIntervalSince1970 + serverClockOffset) * 1000
    }
    private(set) var quota: Quota?
    private(set) var build: ServerBuild?
    private(set) var health: Health?
    private(set) var settingsErrors: [String: String] = [:]
    private var overviewBusy = false
    private var mirrorBusy = false
    private var settingsBusy = false
    private var revision = 0
    private let defaults: UserDefaults
    private let cacheDirectory: URL?
    private var situationCache: SituationCache { SituationCache(base: base, directory: cacheDirectory) }

    // Unit tests run offline, including the hosted application's scene tasks.
    static var isTesting: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil
    }

    /// `cacheDirectory` holds the last list per server; unit tests and DRY runs
    /// keep none unless a test hands one in.
    init(defaults: UserDefaults = PairingDryRun.defaults(), session: URLSession? = nil,
         testingReads: Bool = false, cacheDirectory: URL?? = nil,
         mirrorState: (@MainActor () -> ConnectionState)? = nil,
         seatCloseNow: @escaping @MainActor () -> Date = { Date() }) {
        self.defaults = defaults
        self.seatCloseNow = seatCloseNow
        self.session = session; self.testingReads = testingReads
        self.mirrorState = mirrorState ?? { PocketStore.isTesting && !PocketStub.active ? .winOK : ConnectionMonitor.shared.state }
        self.cacheDirectory = cacheDirectory ?? (PocketStub.activityActive ? ActivityStubFixture.cacheDirectory : (Self.isTesting || TalkLaunch.dryRun || PocketStub.active ? nil : SituationCache.defaultDirectory))
        motion = MotionSettings(defaults: defaults)
        machines = MachineStore(defaults: defaults)
        let resolved = machines.current?.baseURL.absoluteString ?? ""
        base = resolved
        situation = SituationMemory(base: resolved, defaults: defaults)
        recent = RecentSeats(base: resolved, defaults: defaults)
        ActivityStubFixture.prepareCache(base: PocketStub.base, directory: self.cacheDirectory)
        restoreSituation()
        connection.reset(base: machines.current?.baseURL)
    }

    func beginPairing(_ candidate: PairingCandidate) {
        pairingCandidate = candidate; pairingAttempt = UUID(); pairingOpen = true
    }
    func selectMachine(_ id: UUID) {
        machines.select(id); syncMachine()
    }
    func removeMachine(_ id: UUID) {
        machines.remove(id); syncMachine()
    }
    func addMachine(_ pairing: VerifiedPairing) {
        machines.add(base: pairing.candidate.base, hello: pairing.hello); syncMachine()
    }
    @discardableResult func openWebTalk(_ id: String, base target: URL) -> Bool {
        guard Destination.validID(id),
              let machine = machines.machines.first(where: { $0.baseURL == target }) else { return false }
        selectMachine(machine.id)
        navigationPath = [.talk(id)]
        return true
    }
    private func syncMachine() {
        if !Self.isTesting { HubStore.shared.useMachine(machines.current) }
        apply(base: machines.current?.baseURL.absoluteString ?? "")
    }

    /// Put the last list this server sent on screen, before any poll.
    private func restoreSituation() {
        guard let restored = situationCache.load() else { return }
        overview = restored.overview
        lines = restored.lines
        if let page = restored.activity { activity.receive(page); activitySupported = true }
        linesGeneratedAt = MirrorClient.cachedLinesGeneratedAt(base: base, directory: cacheDirectory)
        lastUpdated = restored.savedAt
        overviewFromCache = true
    }

    // Until this phone has been pointed at a server -- by pairing with one or by
    // being given an address -- a failure to connect is not a network problem to
    // retry; it is a setup step nobody has been told about, so the screens say so
    // instead of showing an empty list.
    var isUsingBuiltInBase: Bool { machines.current == nil && defaults.string(forKey: "pocket.baseURL") == nil }
    var needsServerSetup: Bool { isUsingBuiltInBase && overview == nil && overviewError != nil }

    // The polling path sets these through its own private route; the tests need
    // the same state without a network, so the failure is reachable by name.
    func reportOverviewFailureForTesting(_ message: String) {
        overviewError = message
        overview = nil
    }

    /// The rooms worth pulling onto disk before they are asked for, keyed by the
    /// id a room opens on (`Destination.tab`), with what says each one moved.
    var warmCandidates: [TalkWarmCandidate] {
        guard let overview else { return [] }
        return Self.warmCandidates(overview)
    }
    nonisolated static func warmCandidates(_ overview: Overview, now: Double = Date().timeIntervalSince1970 * 1000) -> [TalkWarmCandidate] {
        var seen = Set<String>()
        return Situation.sections(overview, now: now).flatMap(\.entries).compactMap { entry in
            guard case .talk(let id)? = Destination.tab(entry.tab), seen.insert(id).inserted else { return nil }
            let changed = Situation.situationTime(entry.tab)
            return TalkWarmCandidate(id: id, changedAt: changed,
                                     mark: "\(changed.flatMap(OutputTime.integer).map { String($0) } ?? "-")|\(entry.tab.status ?? "")")
        }
    }
    var warmableSessionIDs: [String] { warmCandidates.map(\.id) }

    /// Record an address the person chose, so the setup row stops asking for one.
    /// It does not point the app anywhere: which server is read comes from the
    /// registered machine and nothing else, because a base with no machine behind
    /// it leaves the hello loop with nothing to ask and nothing to wait for.
    func setBase(_ candidate: String) throws {
        let normalized = try APIClient(base: candidate).baseURL.absoluteString
        defaults.set(normalized, forKey: "pocket.baseURL")
    }

    /// Everything that has to be dropped when the phone starts reading a
    /// different server: the lists, the caches, the connection judgement.
    private func apply(base normalized: String) {
        guard normalized != base else { return }
        base = normalized
        navigationPath = []
        revision += 1
        overview = nil; overviewError = nil; lastUpdated = nil; serverClockOffset = 0
        lines = [:]; linesError = nil; linesBusy = false; pendingOverview = nil; pendingLines = nil
        linesGeneratedAt = nil; mirrorAttempted = false; mirrorBusy = false
        activity = ActivityFeed(); activitySupported = nil; activityError = nil; activityBusy = false
        activityLoadingMore = false; pendingOlderActivity = nil
        roleOverrides = [:]; roleRequests = [:]; pendingOverviewRoles = [:]; roleError = nil
        pendingSeatCloses = [:]; seatCloseConfirmation = nil; seatCloseNotice = nil
        pendingOverviewSeatCloses = [:]; overviewRefreshAfterClose = false
        nameOverrides = [:]; renameRequests = [:]; renameSettledTabs = []; pendingOverviewReleasedNames = []
        listInteracting = false; interactionNow = nil
        ConnectionMonitor.shared.mirrorAt = nil
        quota = nil; build = nil; health = nil; settingsErrors = [:]
        overviewBusy = false; settingsBusy = false; pollFailures = 0; overviewFromCache = false
        helloToken = nil
        situation = SituationMemory(base: normalized, defaults: defaults)
        recent = RecentSeats(base: normalized, defaults: defaults)
        restoreSituation()
        connection.reset(base: machines.current?.baseURL)
    }

    func refreshOverview() async {
        await refreshOverview(afterSeatClose: false)
    }

    private func refreshOverview(afterSeatClose: Bool) async {
        guard networkEnabled, !base.isEmpty else { return }
        if overviewBusy {
            if afterSeatClose { overviewRefreshAfterClose = true }
            return
        }
        overviewBusy = true
        let current = revision
        // A read already in flight when the POST finishes cannot settle that close.
        let closesAtRead = pendingSeatCloses.filter { $0.value.awaitingOverview }.mapValues(\.token)
        // Likewise a list read that began while a rename was open cannot release the held name.
        let namesSettledAtRead = renameSettledTabs
        let rolesAtRead = roleRequests.compactMapValues { $0.writer == nil ? $0.token : nil }
        defer {
            if current == revision {
                overviewBusy = false
                if overviewRefreshAfterClose {
                    overviewRefreshAfterClose = false
                    Task { await self.refreshOverview() }
                }
            }
        }
        let metricAttempt = PocketMetrics.situationRead("overview")
        PocketMetrics.readBegan("situation")
        defer { PocketMetrics.readEnded("situation") }
        async let previewRefresh: () = refreshLines()
        async let activityRefresh: () = refreshActivity()
        let overviewStarted = PocketMetrics.now
        do {
            let (value, body) = try await APIClient(base: base, session: session).getWithBody("overview", as: Overview.self)
            let receivedAt = Date()
            guard current == revision, !Task.isCancelled else { return }
            if PocketMetrics.ms(since: overviewStarted) <= 2000,
               let generated = MirrorTime.date(value.generatedAt) {
                serverClockOffset = generated.timeIntervalSince(receivedAt)
            }
            LaunchTalks.shared.observeOverview(value, base: base)
            if listInteracting {
                pendingOverview = value
                pendingOverviewSeatCloses = closesAtRead
                pendingOverviewRoles = rolesAtRead
                pendingOverviewReleasedNames.formUnion(namesSettledAtRead)
            } else { applyOverview(value, reconcilingSeatCloses: closesAtRead, releasingNames: namesSettledAtRead, checkingRoles: rolesAtRead) }
            overviewError = nil; pollFailures = 0; overviewFromCache = false
            ConnectionMonitor.shared.mirrorAt = nil
            connection.receivedList()
            // Every fresh list brings the rooms that moved onto disk, one at a time.
            if !TalkLaunch.dryRun, !TalkLaunch.measureWithoutCache {
                let candidates = Self.warmCandidates(value), base = base
                Task.detached(priority: .background) { await TalkWarmer.shared.consider(candidates, base: base) }
            }
            let cache = situationCache
            Task.detached(priority: .utility) { cache.save(overview: body) }
            PocketMetrics.freshened("situation")
            // The Win server just answered: a good moment to hand it the waits.
            if !TalkLaunch.dryRun {
                let base = base
                Task.detached(priority: .background) { _ = await PocketMetrics.uploader.flush(base: base) }
            }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
            PocketMetrics.situationFailed(error, route: "overview", attempt: metricAttempt)
            overviewError = error.localizedDescription
            connection.failed(error)
        }
        _ = await (previewRefresh, activityRefresh)
    }

    func conversationSnapshot(at date: Date = Date()) -> ConversationSnapshot {
        ConversationSnapshot(overview, lines: lines, now: interactionNow ?? situationNow(date), roles: roleOverrides,
                             excludingTabIDs: Set(pendingSeatCloses.keys), names: nameOverrides)
    }
    func setActivityAtTop(_ value: Bool) {
        activity.atTop = value
        activity.release()
    }
    func showNewActivity() { activity.showNew() }

    private func refreshActivity() async {
        guard !activityBusy else { return }
        activityBusy = true
        let current = revision
        defer { if current == revision { activityBusy = false } }
        do {
            let (page, body) = try await APIClient(base: base, session: session)
                .getWithBody("activity?limit=20", as: ActivityPage.self)
            guard current == revision, !Task.isCancelled else { return }
            if let received = page.generation, let prior = activity.generation, received < prior { return }
            // An undated empty network response cannot establish that cached rows expired.
            if page.events.isEmpty, page.generation == nil, !activity.events.isEmpty || activity.pending != nil { return }
            activity.receive(page)
            activitySupported = true; activityError = nil
            let cache = situationCache
            Task.detached(priority: .utility) { cache.save(activity: body) }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
            if case ClientError.http(404) = error {
                activitySupported = false
                activityError = nil
            } else {
                activityError = "出来事を読み込めませんでした。次の更新で読み直します。"
            }
        }
    }
    func loadOlderActivity() async {
        guard networkEnabled, !base.isEmpty, activitySupported == true,
              activity.hasMore, !activityLoadingMore, pendingOlderActivity == nil, let last = activity.events.last else { return }
        guard let before = OutputTime.integer(last.at) else {
            activityError = "日時を確認できません。一覧を読み直してください"
            return
        }
        activityLoadingMore = true
        let current = revision
        defer { if current == revision { activityLoadingMore = false } }
        do {
            let page = try await APIClient(base: base, session: session)
                .get("activity?limit=20&before=\(before)", as: ActivityPage.self)
            guard current == revision, !Task.isCancelled else { return }
            if listInteracting { pendingOlderActivity = (last, page) }
            else { appendOlderActivity(page, after: last) }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
            activityError = "さらに前の出来事を読み込めませんでした"
        }
    }

    private func appendOlderActivity(_ page: ActivityPage, after last: ActivityEvent) {
        // A refreshed head does not invalidate a request for the same tail.
        guard activitySupported == true, activity.hasMore else { return }
        guard let tail = activity.events.last, tail.id == last.id, tail.at == last.at else {
            activityError = "一覧が変わりました。もう一度、さらに前の会話を読み込んでください"
            return
        }
        activity.append(page)
        activityError = nil
    }

    /// The caller moves the row in this synchronous step, before starting a POST.
    @discardableResult func moveSeat(_ tab: SessionRow, to role: SeatRole) -> Task<Void, Never>? {
        guard let id = tab.tabId, !id.isEmpty, !base.isEmpty else { return nil }
        let previous = roleOverrides[id]
        roleOverrides[id] = role
        roleError = nil
        if let writer = roleRequests[id]?.writer { return writer }
        let current = revision
        let client = SeatRoleClient(base: base, session: session ?? TalkSession.shared)
        let writer = Task { [weak self] in
            var target = role, confirmed = previous
            while self?.revision == current {
                let success: Bool
                do {
                    try await client.set(tabID: id, role: target)
                    confirmed = target
                    success = true
                } catch { success = false }
                guard let self, self.revision == current else { return }
                guard let desired = self.roleOverrides[id] else { self.roleRequests[id] = nil; return }
                // Several taps during this write collapse to the latest displayed choice.
                if desired != target { target = desired; continue }
                if !success {
                    self.roleOverrides[id] = confirmed
                    self.roleError = "席を移せませんでした。元に戻しました。"
                }
                if confirmed == nil || (client.dryRun && !PocketStub.activityActive) { self.roleRequests[id] = nil }
                else { self.roleRequests[id]?.writer = nil }
                return
            }
        }
        roleRequests[id] = RoleMove(writer: writer)
        return writer
    }
    func clearRoleError() { roleError = nil }

    #if DEBUG
    func clearRoleOverrideForTesting(tabID: String) { roleOverrides[tabID] = nil }
    #endif

    @discardableResult
    func requestSeatClose(_ seat: ConversationSeat, source: SeatCloseSource) -> Task<Void, Never>? {
        guard let target = SeatCloseTarget(seat), !base.isEmpty, pendingSeatCloses[target.tabID] == nil else { return nil }
        if let busy = SeatCloseBusyState.known(seat) {
            seatCloseConfirmation = .init(target: target, busy: busy, source: source, base: base, revision: revision, createdAt: seatCloseNow())
            return nil
        }
        return closeSeat(target, confirmBusy: false, source: source)
    }

    func cancelSeatCloseConfirmation(_ id: UUID) {
        if seatCloseConfirmation?.id == id { seatCloseConfirmation = nil }
    }

    @discardableResult
    func confirmSeatClose(_ confirmation: SeatCloseConfirmation) -> Task<Void, Never>? {
        guard confirmation.base == base, confirmation.revision == revision else { return nil }
        return closeSeat(confirmation.target, confirmBusy: true, source: confirmation.source)
    }

    /// Presenters report actual visibility, including the offset drawer. Expiry
    /// happens on re-entry only; a confirmation already on screen never times out.
    func setSeatCloseSource(_ source: SeatCloseSource, visible: Bool, confirmationVisible: Bool? = nil) {
        let now = seatCloseNow()
        if visible && (confirmationVisible ?? visible) {
            let entered = visibleSeatCloseConfirmationSources.insert(source).inserted
            if let prompt = seatCloseConfirmation, prompt.source == source,
               entered, now.timeIntervalSince(prompt.createdAt) > 10 { seatCloseConfirmation = nil }
        } else {
            visibleSeatCloseConfirmationSources.remove(source)
        }
        if visible {
            let entered = visibleSeatCloseSources.insert(source).inserted
            if let notice = seatCloseNotice, notice.source == source,
               entered, now.timeIntervalSince(notice.createdAt) > 5 { seatCloseNotice = nil }
        } else {
            let wasVisible = visibleSeatCloseSources.remove(source) != nil
            if wasVisible, seatCloseNotice?.source == source { seatCloseNotice = nil }
        }
    }

    func clearSeatCloseNotice(_ id: UUID) {
        if seatCloseNotice?.id == id { seatCloseNotice = nil }
    }

    private func closeSeat(_ target: SeatCloseTarget, confirmBusy: Bool, source: SeatCloseSource) -> Task<Void, Never>? {
        guard !base.isEmpty, pendingSeatCloses[target.tabID] == nil else { return nil }
        let token = UUID(), current = revision
        withAnimation(motion.rowAnimation) {
            pendingSeatCloses[target.tabID] = PendingSeatClose(token: token)
        }
        seatCloseConfirmation = nil
        seatCloseNotice = nil
        let client = SeatCloseClient(base: base, session: session)
        return Task { [weak self] in
            guard self?.revision == current else { return }
            let result: SeatCloseResult
            do { result = try await client.close(target, confirmBusy: confirmBusy) }
            catch { result = .unavailable }
            guard let self, self.revision == current, self.pendingSeatCloses[target.tabID]?.token == token else { return }
            withAnimation(self.motion.rowAnimation) {
                if result.keepsHidden { self.pendingSeatCloses[target.tabID]?.awaitingOverview = true }
                else { self.pendingSeatCloses[target.tabID] = nil }
            }
            if case .busy(let busy) = result {
                if self.visibleSeatCloseConfirmationSources.contains(source) {
                    self.seatCloseConfirmation = .init(target: target, busy: busy, source: source,
                                                       base: self.base, revision: current, createdAt: self.seatCloseNow())
                }
            } else if let message = result.notice(name: target.name) {
                var noticeSource = source
                if let destination = source.talkDestination {
                    if result.keepsHidden, self.navigationPath.last == destination {
                        self.navigationPath.removeLast()
                    }
                    noticeSource = .destination(self.navigationPath.last)
                }
                // Hidden destinations apply the five-second expiry on re-entry.
                self.seatCloseNotice = .init(message: message, source: noticeSource, createdAt: self.seatCloseNow())
            }
            await self.refreshOverview(afterSeatClose: true)
        }
    }

    func setListInteracting(_ value: Bool, at date: Date = Date()) {
        if value && !listInteracting { interactionNow = situationNow(date) }
        if !value { interactionNow = nil }
        listInteracting = value
        activity.interacting = value
        activity.release()
        if !value, let pending = pendingOlderActivity {
            pendingOlderActivity = nil
            appendOlderActivity(pending.page, after: pending.last)
        }
        if !value, let pending = pendingOverview {
            pendingOverview = nil
            let closes = pendingOverviewSeatCloses
            pendingOverviewSeatCloses = [:]
            let released = pendingOverviewReleasedNames
            pendingOverviewReleasedNames = []
            let roles = pendingOverviewRoles
            pendingOverviewRoles = [:]
            applyOverview(pending, reconcilingSeatCloses: closes, releasingNames: released, checkingRoles: roles)
        }
        if !value, let pending = pendingLines {
            pendingLines = nil
            applyLines(pending)
        }
    }

    private func applyLines(_ value: [String: PreviewLine]) {
        if listInteracting {
            pendingLines = value
        } else {
            // Previews can now wrap to a second line. Animate their height
            // through the same row setting, and defer it while scrolling.
            withAnimation(lines.isEmpty ? nil : motion.rowAnimation) { lines = value }
        }
    }

    /// Gives the seat a new name at once and asks the PC to do the same. A plain refusal puts back the
    /// name it had and says so on the talk screen. When the answer is uncertain (no reply, 503, an
    /// unreadable reply) no name is claimed: the held name is dropped and the list is read again.
    /// One request per seat at a time; the write is never repeated.
    @discardableResult
    func renameSeat(sessionID: String, label raw: String, source: SeatCloseSource,
                    talk: TalkStore? = nil) -> Task<Void, Never>? {
        guard !base.isEmpty, case .valid(let label) = SeatRename.check(raw),
              Destination.validID(sessionID) else { return nil }
        let seat = conversationSnapshot().seats.first { Destination.tab($0.tab) == .talk(sessionID) }
        // A seat the list does not know has no tab id: only the talk title can be held for it.
        let tabID = seat?.tab.tabId
        let key = tabID ?? "session:\(sessionID)"
        guard renameRequests[key] == nil else {
            seatCloseNotice = .init(message: Copy.renameBusy, source: source, createdAt: seatCloseNow())
            return nil
        }
        let token = UUID(), current = revision
        let previousName = tabID.flatMap { nameOverrides[$0] }, previousTitle = talk?.renamedTitle
        renameRequests[key] = token
        if let tabID { renameSettledTabs.remove(tabID) }
        holdName(label, tabID: tabID)
        talk?.setRenamedTitle(label)
        seatCloseNotice = nil
        let client = SeatRenameClient(base: base, session: session)
        return Task { [weak self] in
            var failure: SeatRenameFailure?
            var confirmed = label
            do { confirmed = try await client.rename(sessionID: sessionID, label: label).label }
            catch { failure = error as? SeatRenameFailure ?? (error is URLError ? .unavailable : .other) }
            guard let self, self.revision == current, self.renameRequests[key] == token else { return }
            self.renameRequests[key] = nil
            if let tabID { self.renameSettledTabs.insert(tabID) }
            if let failure {
                self.seatCloseNotice = .init(message: failure.notice, source: source, createdAt: self.seatCloseNow())
                if failure.isDefiniteRefusal {
                    self.holdName(previousName, tabID: tabID)
                    talk?.setRenamedTitle(previousTitle)
                    talk?.renameRequestFinished()
                } else {
                    // The PC may have taken the name. Claim neither name; the list, read next, says which.
                    self.holdName(nil, tabID: tabID)
                    talk?.setRenamedTitle(nil)
                    await self.refreshOverview(afterSeatClose: true)
                }
                return
            }
            if confirmed != label {
                self.holdName(confirmed, tabID: tabID)
                talk?.setRenamedTitle(confirmed)
            }
            talk?.renameRequestFinished()
            // The server drops its cached list on success, so this read brings the new name.
            await self.refreshOverview(afterSeatClose: true)
        }
    }

    /// The name the list shows for a tab until the server's own list carries it. Without a tab id there is nothing to hold.
    private func holdName(_ name: String?, tabID: String?) {
        guard let tabID else { return }
        withAnimation(motion.rowAnimation) { nameOverrides[tabID] = name }
    }

    private func applyOverview(_ value: Overview, reconcilingSeatCloses closes: [String: UUID] = [:],
                               releasingNames released: Set<String> = [], checkingRoles roles: [String: UUID] = [:]) {
        let now = Date()
        let serverNow = situationNow(now)
        for tab in value.rows.flatMap({ $0.panes ?? [] }).flatMap({ $0.tabs ?? [] }) {
            guard let id = tab.tabId, let token = roles[id], roleRequests[id]?.token == token,
                  let role = roleOverrides[id] else { continue }
            // Only a direct list started after this write can settle it. Allow one stale list.
            if ConversationSnapshot.role(tab) != role {
                if roleRequests[id]?.disagreed == false { roleRequests[id]?.disagreed = true; continue }
                roleError = "席の移動を確認できませんでした。PC の表示に合わせました。"
            }
            roleOverrides[id] = nil
            roleRequests[id] = nil
        }
        for tab in value.rows.flatMap({ $0.panes ?? [] }).flatMap({ $0.tabs ?? [] }) {
            if let id = tab.tabId, renameRequests[id] == nil, let name = nameOverrides[id],
               released.contains(id) || SessionPreview.name(tab) == name {
                nameOverrides[id] = nil
                renameSettledTabs.remove(id)
            }
        }
        func waiting(_ snapshot: Overview?) -> Int {
            snapshot.map { Situation.sections($0, now: serverNow)
                .first(where: { $0.group == .waiting })?.entries.count ?? 0 } ?? 0
        }
        let increased = overview != nil && waiting(value) > waiting(overview)
        withAnimation(overview == nil ? nil : motion.rowAnimation) {
            // Applying the new facts and releasing the exclusion is one change:
            // an absent tab stays gone; a still-present tab returns in server order.
            for (id, token) in closes where pendingSeatCloses[id]?.token == token {
                pendingSeatCloses[id] = nil
            }
            overview = value
            lastUpdated = now
        }
        if increased { motion.waitingIncreased() }
        // The same bucket the list shows first is what gets announced.
        let attention = Situation.sections(value, now: serverNow)
            .first(where: { $0.group == .waiting })?.entries ?? []
        PocketAlerts.shared.raise(attention, lines: lines, badge: attention.count)
    }

    private func refreshLines() async {
        guard !linesBusy else { return }
        linesBusy = true
        let current = revision
        defer { if current == revision { linesBusy = false } }
        let metricAttempt = PocketMetrics.situationRead("lines")
        PocketMetrics.readBegan("situation")
        defer { PocketMetrics.readEnded("situation") }
        do {
            let (value, body) = try await APIClient(base: base, session: session).getWithBody("lines", as: PreviewLines.self)
            guard current == revision, !Task.isCancelled else { return }
            applyLines(value.lines ?? [:]); linesError = nil
            linesGeneratedAt = MirrorTime.generatedAt(body)
            let cache = situationCache
            Task.detached(priority: .utility) { cache.save(lines: body) }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
            PocketMetrics.situationFailed(error, route: "lines", attempt: metricAttempt)
            // Previews restored from the phone stay with the rows they belong to.
            if !overviewFromCache { applyLines([:]) }
            linesError = error.localizedDescription
        }
    }

    func refreshMirror() async {
        guard networkEnabled, !base.isEmpty, !HarnessEndpoint.base(defaults: defaults).isEmpty,
              MirrorPolicy.shouldRead(mirrorState()), !mirrorBusy else { return }
        mirrorBusy = true
        mirrorAttempted = true
        let current = revision
        defer { if current == revision { mirrorBusy = false } }
        let client = MirrorClient(base: HarnessEndpoint.base(defaults: defaults), session: session ?? TalkSession.shared)
        do {
            let result: MirrorResult<Overview> = try await client.read("overview")
            guard current == revision, MirrorPolicy.shouldRead(mirrorState()), !Task.isCancelled else { return }
            if overview == nil || MirrorPolicy.isNewer(result.value.generatedAt, than: overview?.generatedAt) {
                if listInteracting {
                    pendingOverview = result.value
                    pendingOverviewSeatCloses = [:]
                    pendingOverviewRoles = [:]
                } else { applyOverview(result.value) }
                overviewFromCache = false
                overviewError = nil
                ConnectionMonitor.shared.mirrorAt = result.mirror.date
                lastUpdated = result.mirror.date
            }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
        }
        do {
            let result: MirrorResult<PreviewLines> = try await client.read("lines")
            guard current == revision, MirrorPolicy.shouldRead(mirrorState()), !Task.isCancelled else { return }
            let generated = MirrorTime.generatedAt(result.body)
            if lines.isEmpty || MirrorPolicy.isNewer(generated, than: linesGeneratedAt) {
                applyLines(result.value.lines ?? [:])
                linesGeneratedAt = generated
                linesError = nil
            }
        } catch {
            guard current == revision, !Task.isCancelled else { return }
        }
    }

    private func pollMirror() async {
        var nextRead = Date.distantPast
        while !Task.isCancelled {
            if MirrorPolicy.shouldRead(mirrorState()) {
                if Date() >= nextRead {
                    nextRead = Date().addingTimeInterval(15)
                    await refreshMirror()
                }
            } else {
                nextRead = .distantPast
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func refreshHello() async -> Bool {
        guard networkEnabled, !base.isEmpty, helloToken == nil, let machine = machines.current else { return false }
        let token = UUID()
        helloToken = token
        let current = revision
        let metricAttempt = PocketMetrics.situationRead("hello")
        PocketMetrics.readBegan("situation")
        defer { PocketMetrics.readEnded("situation") }
        connection.beginHello()
        defer { if helloToken == token { helloToken = nil } }
        do {
            let hello: HelloResponse = try await APIClient(base: base, session: session).get("hello")
            guard current == revision, helloToken == token, !Task.isCancelled else { return false }
            try connection.receivedHello(hello)
            machines.update(hello, for: machine.id)
            if !Self.isTesting { HubStore.shared.useMachine(machines.current) }
            return true
        } catch {
            guard current == revision, helloToken == token, !Task.isCancelled else { return false }
            PocketMetrics.situationFailed(error, route: "hello", attempt: metricAttempt)
            connection.failed(error)
            return false
        }
    }
    /// Answers whether the server itself replied, which is not the same as the
    /// attempt having gone well: the list can still fail behind a hello that
    /// came back.
    @discardableResult func retryConnection() async -> Bool {
        guard !Task.isCancelled else { return false }
        if helloToken != nil {
            // A path change also skips the poll delay. Suspend here until the owner
            // finishes, leaving needsHello for exactly one new attempt on that path.
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { helloWaiters[id] = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in self?.helloWaiters.removeValue(forKey: id)?.resume() }
            }
            return false
        }
        let current = revision
        let helloOK = await refreshHello()
        guard current == revision, !Task.isCancelled else { return helloOK }
        if helloOK { await refreshOverview() }
        guard current == revision, !Task.isCancelled else { return helloOK }
        connection.endAttempt(success: helloOK && connection.state.isConnected)
        return helloOK
    }
    /// How long the loop waits before asking again. A hello that answered says
    /// the server is reachable whatever the list did, so a list that failed
    /// anyway is asked for again at about the healthy cadence instead of the
    /// offline backoff. Measured 2026-09-19: the first list lost the race with
    /// the tunnel coming up, and the phone then sat out 4.2s of backoff with
    /// the server answering hello in 15ms.
    /// It never asks faster than the 5s a healthy phone already asks at for
    /// long: the list is the expensive route (2026-09-15: repeated list reads
    /// are what saturated the server), so a PC that answers hello while its
    /// list keeps failing is given the healthy cadence, not a tight loop.
    nonisolated static func pollWait(failures: Int, helloOK: Bool) -> Int {
        guard failures > 0 else { return 5 }
        guard helloOK else { return PairingMonitor.retryDelay(failures: failures) }
        return failures <= 2 ? 2 : 5
    }
    // One foreground loop owns hello + list polling and the shared 2/4/8 backoff.
    func pollOverview() async {
        guard networkEnabled, !base.isEmpty else { return }
        // A newly active scene must not wait for the canceled scene request to unwind.
        helloToken = nil
        let monitorToken = connection.start()
        let mirrorTask = Task { await pollMirror() }
        defer { mirrorTask.cancel(); connection.stop(token: monitorToken) }
        while !Task.isCancelled {
            let helloOK = await retryConnection()
            await connection.waitForRetry(
                seconds: Self.pollWait(failures: connection.failures, helloOK: helloOK)
            )
        }
    }

    func refreshSettings() async {
        guard networkEnabled, !base.isEmpty, !settingsBusy else { return }
        settingsBusy = true
        let current = revision
        defer { if current == revision { settingsBusy = false } }
        do {
            let client = try APIClient(base: base, session: session)
            async let quotaResult = capture { try await client.get("quota", as: Quota.self) }
            async let buildResult = capture { try await client.get("build", as: ServerBuild.self) }
            async let healthResult = capture { try await client.get("health", as: Health.self) }
            let (q, b, h) = await (quotaResult, buildResult, healthResult)
            guard current == revision, !Task.isCancelled else { return }
            switch q {
            case .success(let value): quota = value; settingsErrors["quota"] = nil
            case .failure(let error): settingsErrors["quota"] = error.localizedDescription
            }
            switch b {
            case .success(let value): build = value; settingsErrors["build"] = nil
            case .failure(let error): settingsErrors["build"] = error.localizedDescription
            }
            switch h {
            case .success(let value): health = value; settingsErrors["health"] = nil
            case .failure(let error): settingsErrors["health"] = error.localizedDescription
            }
        } catch { settingsErrors["base"] = error.localizedDescription }
    }
}

private func capture<T: Sendable>(_ operation: @Sendable () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await operation()) } catch { return .failure(error) }
}
