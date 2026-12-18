import Foundation
import Observation
import CryptoKit

struct HubIndexSnapshot: Sendable {
    let id = UUID()
    let items: [HubItem]
    let inbox: [HubInboxEntry]
}

// All disk IO and index parsing happen off the main actor. Compare the original
// JSON bytes before decoding; keep the exact server bytes in Caches.
actor HubIndexCache {
    private var base = ""
    private var raw: [String: Data] = [:]
    private var etags: [String: String] = [:]
    private var refreshed: Date?
    private var snapshot: HubIndexSnapshot?
    private var generation = 0
    private var rewriteAll = false
    enum Scope { case all, search, inbox }
    private let names: [String]
    private let tagsName: String
    private let session: URLSession?
    /// What to use when a test did not hand a session in: the pairing stub while
    /// a dry run is on, the shared session otherwise.
    private var effectiveSession: URLSession {
        session ?? (PairingDryRun.enabled ? PairingDryRun.session : .shared)
    }
    // Entering the screen again within this window reuses what is already held;
    // a pull to refresh and a change of source both ask for the network anyway.
    static let refreshInterval: TimeInterval = 20

    init(session: URLSession? = nil, scope: Scope = .all) {
        self.session = session
        let search = ["search.json", "search.m1book.json"], inbox = ["inbox.json", "inbox.m1book.json"]
        names = switch scope { case .all: search + inbox; case .search: search; case .inbox: inbox }
        tagsName = scope == .inbox ? "inbox-etags.json" : "etags.json"
    }

    private func directory(_ base: String) -> URL {
        let hash = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PocketHub/\(hash)", isDirectory: true)
    }
    func cached(base: String) -> HubIndexSnapshot? {
        if self.base == base { return snapshot }
        generation += 1; rewriteAll = false
        self.base = base; raw = [:]; etags = [:]; refreshed = nil; snapshot = nil
        let readStart = HubPerf.now()
        for name in names { raw[name] = try? Data(contentsOf: directory(base).appendingPathComponent(name)) }
        // The validators live beside the bytes they belong to, so a cold start
        // can ask the server whether anything changed instead of re-reading it all.
        if let data = try? Data(contentsOf: directory(base).appendingPathComponent(tagsName)),
           let object = try? JSONSerialization.jsonObject(with: data), let stored = object as? [String: String] {
            etags = stored.filter { names.contains($0.key) }
        }
        HubPerf.mark("cache.read", since: readStart, detail: "bytes=\(raw.values.reduce(0) { $0 + $1.count })")
        snapshot = try? decode(raw)
        if snapshot == nil { etags = [:] }
        return snapshot
    }
    func current(base: String) -> HubIndexSnapshot? {
        self.base == base ? snapshot : nil
    }
    // app.js shardUrls 769 / fetchJsonArray 778 / mergeById 806 / mergeInbox 825.
    func refresh(base: String, force: Bool = false) async throws -> HubIndexSnapshot? {
        let netStart = HubPerf.now()
        if !force, self.base == base, snapshot != nil, let refreshed,
           Date().timeIntervalSince(refreshed) < Self.refreshInterval {
            HubPerf.mark("net.refresh", since: netStart, detail: "skipped=1")
            return nil
        }
        guard self.base == base else { return nil }
        generation += 1
        let request = generation
        refreshed = nil
        let url = try APIClient(base: base).baseURL
        let names = self.names, session = self.effectiveSession
        // A validator is only worth sending while the bytes it validates are held.
        let tags = self.base == base ? etags.filter { raw[$0.key] != nil } : [:]
        let answers = try await withThrowingTaskGroup(of: (String, Data?, String?).self) { group in
            for name in names {
                group.addTask {
                    var request = URLRequest(url: url.appendingPathComponent("mobile/" + name),
                                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                    // Whatever the server sent goes back exactly as it arrived: a
                    // rewritten validator matches nothing on the other side.
                    if let tag = tags[name] { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
                    let (data, response) = try await session.data(for: PocketDevice.request(request))
                    guard let http = response as? HTTPURLResponse else { throw HubError.invalidResponse }
                    if http.statusCode == 304 { return (name, nil, tags[name]) }
                    if http.statusCode == 404 && name != "search.json" { return (name, Data("[]".utf8), nil) }
                    guard (200..<300).contains(http.statusCode) else { throw HubError.http(http.statusCode) }
                    return (name, data, http.value(forHTTPHeaderField: "Etag"))
                }
            }
            var result: [(String, Data?, String?)] = []
            for try await answer in group { result.append(answer) }
            return result
        }
        guard self.base == base, request == generation else { return nil }
        var fetched: [String: Data] = [:]
        var nextTags = etags
        for (name, data, tag) in answers {
            if let data { fetched[name] = data }
            nextTags[name] = tag
        }
        HubPerf.mark("net.refresh", since: netStart,
                     detail: "bytes=\(fetched.values.reduce(0) { $0 + $1.count }) notModified=\(names.count - fetched.count)")
        let bytes = raw.merging(fetched) { _, new in new }
        let directory = directory(base)
        let changed = bytes != raw || snapshot == nil
        do {
            let next = changed ? try decode(bytes) : nil
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if changed || rewriteAll {
                // A crash between atomic shard writes must not leave old validators on new bytes.
                try writeTags([:], to: directory)
                let rewrite = rewriteAll
                rewriteAll = true
                for (name, data) in bytes where rewrite || raw[name] != data {
                    try data.write(to: directory.appendingPathComponent(name), options: .atomic)
                }
            }
            if changed || rewriteAll || nextTags != etags { try writeTags(nextTags, to: directory) }
            rewriteAll = false
            raw = bytes; etags = nextTags; refreshed = Date()
            if let next { snapshot = next }
            return next
        } catch {
            etags = [:]
            throw error
        }
    }
    private func writeTags(_ tags: [String: String], to directory: URL) throws {
        try JSONSerialization.data(withJSONObject: tags, options: .sortedKeys)
            .write(to: directory.appendingPathComponent(tagsName), options: .atomic)
    }
    private func decode(_ bytes: [String: Data]) throws -> HubIndexSnapshot {
        guard let primary = names.first, bytes[primary] != nil else { throw HubError.invalidResponse }
        let start = HubPerf.now()
        let base = try HubJSON.rows(bytes["search.json"]).compactMap(HubItem.init(json:))
        let extra = try HubJSON.rows(bytes["search.m1book.json"]).compactMap(HubItem.init(json:))
        let inbox = try HubJSON.rows(bytes["inbox.json"]).compactMap(HubInboxEntry.init(json:))
        let inboxExtra = try HubJSON.rows(bytes["inbox.m1book.json"]).compactMap(HubInboxEntry.init(json:))
        let snapshot = HubIndexSnapshot(items: HubRules.sortByMDesc(HubRules.mergeByID(base, extra)),
                                        inbox: HubRules.mergeInbox(inbox, inboxExtra))
        HubPerf.mark("decode", since: start, detail: "rows=\(snapshot.items.count)")
        return snapshot
    }
}

/// How prefs reach the server. The tests hand in their own; the app uses HubPrefsClient.
struct HubPrefsTransport: Sendable {
    var get: @Sendable (String) async throws -> HubPrefs
    var merge: @Sendable (String, HubPrefsMerge) async throws -> HubPrefs

    static let network = HubPrefsTransport(
        get: { base in try await HubPrefsClient(base: base).get() },
        merge: { base, operation in try await HubPrefsClient(base: base).merge(operation) })

    /// The same transport, reading through a session a test handed in. Writes
    /// keep their own session: HubPrefsClient.merge refuses redirects with a
    /// delegate of its own, which an injected session could not carry.
    static func network(session: URLSession?) -> HubPrefsTransport {
        guard let session else { return network }
        return HubPrefsTransport(
            get: { base in try await HubPrefsClient(base: base).get(session: session) },
            merge: { base, operation in try await HubPrefsClient(base: base).merge(operation) })
    }
}

@MainActor @Observable final class HubStore {
    static let shared = HubStore()
    private(set) var base: String
    private(set) var prefsBase: String
    private(set) var items: [HubItem] = []
    private(set) var itemByID: [String: HubItem] = [:]
    private(set) var inbox: [HubInboxEntry] = []
    // Bumped whenever the index changes, so the list's derived values can be
    // keyed on a comparison that costs nothing.
    private(set) var indexRevision = 0
    private(set) var prefs = HubPrefs()
    private var confirmed = HubPrefs()
    private struct SavedPrefs: Codable { let confirmed: HubPrefs }
    private(set) var loading = false
    private(set) var prefsBusy = false
    private(set) var error: String?
    private(set) var offlineNotice: String?
    var saveError: String?
    private let defaults: UserDefaults
    let cache: HubIndexCache
    private let inboxCache: HubIndexCache
    @ObservationIgnored private var inboxTask: Task<Void, Never>?
    private let session: URLSession?
    private let testingReads: Bool
    private var loadedBase: String?
    private var appliedIndex: UUID?
    private var revision = 0
    private var prefsRevision = 0
    private var offlineShown = false
    /// Writes that could not reach the prefs server, oldest first.
    private(set) var pendingPrefs: [HubPendingPref] = []
    private var queuedNoticeShown = false
    private var flushing = false
    private var pendingBatch = 0
    private let transport: HubPrefsTransport
    /// Injected transports run under test; the real one stays off there, as before.
    private let networkAllowed: Bool
    /// A hand-in transport answers whatever base it is given, so an empty one
    /// (nothing paired yet) is only a reason to hold back the real transport.
    private let transportInjected: Bool
    private var prefsReachable: Bool { transportInjected || !prefsBase.isEmpty }
    private var outbox: HubPrefsOutbox { HubPrefsOutbox(defaults: defaults, base: prefsBase) }

    init(defaults: UserDefaults = .standard, transport: HubPrefsTransport? = nil,
         session: URLSession? = nil, testingReads: Bool = false) {
        self.defaults = defaults
        self.transport = transport ?? .network(session: session)
        networkAllowed = transport != nil || !PocketStore.isTesting
        transportInjected = transport != nil
        self.session = session; self.testingReads = testingReads
        cache = HubIndexCache(session: session, scope: .search)
        inboxCache = HubIndexCache(session: session, scope: .inbox)
        // The shelf hangs off the machine this phone paired with; there is no
        // built-in hub address to fall back on any more.
        let machine = MachineStore.selected(defaults: defaults)
        base = machine?.resolvedHubOrigin.absoluteString ?? ""
        prefsBase = machine?.resolvedHubOrigin.absoluteString ?? ""
        restorePrefs()
    }
    private func restorePrefs() {
        pendingPrefs = outbox.load()
        confirmed = HubPrefs()
        if defaults.string(forKey: "hub.prefs.cacheURL") == prefsBase,
           let data = defaults.data(forKey: "hub.prefs.cache") {
            if let saved = try? JSONDecoder().decode(SavedPrefs.self, from: data) {
                confirmed = saved.confirmed
            } else if let old = try? JSONDecoder().decode(HubPrefs.self, from: data) {
                // Older caches included pending toggles. Recover their starting state once.
                confirmed = old
                for pending in pendingPrefs.reversed() {
                    confirmed.fav.subtract(pending.addFav); confirmed.fav.formUnion(pending.delFav)
                    confirmed.read.subtract(pending.addRead)
                }
                saveCache()
            }
        }
        applyPending()
    }
    private func applyPending() {
        prefs = confirmed
        for pending in pendingPrefs { prefs.apply(pending.operation) }
    }
    func useMachine(_ machine: Machine?) {
        let next = machine?.resolvedHubOrigin.absoluteString ?? ""
        if next.isEmpty {
            revision += 1; prefsRevision += 1
            base = ""; prefsBase = ""; items = []; inbox = []; itemByID = [:]
            pendingPrefs = []; queuedNoticeShown = false
            confirmed = HubPrefs(); prefs = HubPrefs(); loadedBase = nil; appliedIndex = nil; loading = false; prefsBusy = false
            error = nil; offlineNotice = nil; saveError = nil; offlineShown = false
        } else { try? setURLs(base: next, prefs: next) }
    }
    private func setURLs(base: String, prefs: String) throws {
        let nextBase = try APIClient(base: base).baseURL.absoluteString
        let nextPrefs = try APIClient(base: prefs).baseURL.absoluteString
        guard nextBase != self.base || nextPrefs != prefsBase else { return }
        revision += 1; prefsRevision += 1; loading = false; prefsBusy = false
        if nextBase != self.base {
            items = []; inbox = []; itemByID = [:]; loadedBase = nil; appliedIndex = nil; error = nil; indexRevision += 1
        }
        if nextPrefs != prefsBase { offlineShown = false; offlineNotice = nil; queuedNoticeShown = false }
        self.base = nextBase; prefsBase = nextPrefs
        restorePrefs()
        saveError = nil
    }
    var waitingForDocument: Bool {
        loading || (!base.isEmpty && appliedIndex == nil && error == nil)
    }
    func refresh(force: Bool = false) async {
        guard (!PocketStore.isTesting || testingReads), !base.isEmpty, !loading else { return }
        loading = true
        let current = revision, source = base
        defer { if current == revision { loading = false } }
        if loadedBase != source {
            let saved = await cache.cached(base: source)
            guard current == revision else { return }
            loadedBase = source
            if let saved { apply(saved) }
        }
        refreshInbox(source: source, current: current, force: force)
        async let preferences: () = refreshPrefs()
        do {
            _ = try await cache.refresh(base: source, force: force)
            // A canceled caller may have left a newer snapshot even on a 304 or a cache hit.
            let latest = await cache.current(base: source)
            guard current == revision, !Task.isCancelled else { return }
            if let latest { apply(latest) }
            error = nil
        } catch {
            if current == revision && !Task.isCancelled { self.error = error.localizedDescription }
        }
        await preferences
    }
    private func apply(_ value: HubIndexSnapshot) {
        guard appliedIndex != value.id else { return }
        appliedIndex = value.id
        if items != value.items {
            items = value.items
            itemByID = Dictionary(uniqueKeysWithValues: items.map { ($0.i, $0) })
            indexRevision += 1
        }
    }
    // The list has no inbox section. Keep its data warm without joining its
    // network, decoding or disk failures to the visible search index.
    private func refreshInbox(source: String, current: Int, force: Bool) {
        inboxTask?.cancel()
        inboxTask = Task { [weak self, inboxCache] in
            guard !Task.isCancelled else { return }
            let saved = await inboxCache.cached(base: source)
            guard !Task.isCancelled, self?.revision == current else { return }
            if let saved { self?.applyInbox(saved) }
            do {
                _ = try await inboxCache.refresh(base: source, force: force)
                guard let latest = await inboxCache.current(base: source),
                      !Task.isCancelled, self?.revision == current else { return }
                self?.applyInbox(latest)
            } catch { /* Keep the last available inbox. */ }
        }
    }
    private func applyInbox(_ value: HubIndexSnapshot) {
        if inbox != value.inbox { inbox = value.inbox; indexRevision += 1 }
    }
    deinit { inboxTask?.cancel() }
    // app.js normalizePrefs 333 / showOfflineOnce 1124 / syncPrefs 1137.
    func refreshPrefs() async {
        guard (networkAllowed || testingReads), prefsReachable, !prefsBusy else { return }
        let current = revision, prefToken = prefsRevision
        do {
            let value = try await transport.get(prefsBase)
            guard current == revision, prefToken == prefsRevision, !prefsBusy else { return }
            // What is still waiting stays on screen over what the server has.
            confirmed = value; saveCache(); applyPending()
            // The server answered, so whatever was waiting can go now.
            if !pendingPrefs.isEmpty { await flushPendingPrefs() }
        } catch {
            guard current == revision, prefToken == prefsRevision, !prefsBusy else { return }
            showOfflineOnce()
        }
    }
    private func showOfflineOnce() {
        guard !offlineShown else { return }
        offlineShown = true
        offlineNotice = "保存はこの端末のみ (ハブ未接続)"
    }
    private func saveCache() {
        if let data = try? JSONEncoder().encode(SavedPrefs(confirmed: confirmed)) {
            defaults.set(data, forKey: "hub.prefs.cache")
            defaults.set(prefsBase, forKey: "hub.prefs.cacheURL")
        }
    }
    // app.js toggleFavorite 1186. Document star uses manual prefs, not index f.
    func toggleFavorite(_ id: String) async {
        guard HubLaunch.validID(id), !prefsBusy else { return }
        let active = prefs.fav.contains(id)
        let operation = HubPrefsMerge(addFav: active ? [] : [id], delFav: active ? [id] : [])
        await merge(operation)
    }
    // app.js markInboxRead 1482 (add_read); no automatic read on opening.
    func markRead(_ id: String) async {
        guard HubLaunch.validID(id), !prefsBusy else { return }
        await merge(HubPrefsMerge(addRead: [id]))
    }
    private func merge(_ operation: HubPrefsMerge) async {
        guard networkAllowed, prefsReachable else { return }
        let current = revision
        prefsBusy = pendingPrefs.isEmpty
        if pendingPrefs.isEmpty { pendingBatch += 1 }
        prefsRevision += 1; saveError = nil
        pendingPrefs.append(HubPendingPref(operation))
        outbox.save(pendingPrefs)
        prefs.apply(operation)
        await flushPendingPrefs()
        if current == revision { prefsBusy = false }
    }

    private func showQueuedOnce() {
        if !queuedNoticeShown {
            queuedNoticeShown = true
            offlineNotice = ConnectionCopy.prefsQueued
        }
    }

    /// Send what is waiting, oldest first. Stops at the first write that still cannot
    /// get through; drops one the server refuses and reads the server's state after.
    func flushPendingPrefs() async {
        guard networkAllowed, !flushing, !pendingPrefs.isEmpty else { return }
        if await sendPendingPrefs(), !prefsBusy { await refreshPrefs() }
    }

    // Release the writer before awaiting a refusal read. A new star can arrive during that read.
    private func sendPendingPrefs() async -> Bool {
        flushing = true
        defer { flushing = false }
        var refusedRevision: Int?
        while let next = pendingPrefs.first {
            let current = revision, base = prefsBase, batch = pendingBatch
            let result: Result<HubPrefs, Error>
            do { result = .success(try await transport.merge(base, next.operation)) }
            catch { result = .failure(error) }
            // A machine change can replace the queue, even with an identical first operation.
            guard base == prefsBase, batch == pendingBatch, pendingPrefs.first == next else { continue }
            switch result {
            case .success(let value):
                // After a round trip acknowledge only this write, never the old PC snapshot.
                if current == revision { confirmed = value }
                else { confirmed.apply(next.operation) }
                saveCache()
            case .failure(let error):
                if HubPrefsFailure.of(error) == .unreachable { showQueuedOnce(); return false }
                saveError = "保存できなかった"
                refusedRevision = revision
            }
            prefsRevision += 1
            pendingPrefs.removeFirst()
            outbox.save(pendingPrefs)
            applyPending()
        }
        queuedNoticeShown = false
        if offlineNotice == ConnectionCopy.prefsQueued { offlineNotice = nil }
        return refusedRevision == revision
    }
    func documentURL(_ item: HubItem) throws -> URL {
        let href = try HubRules.makeHref(item.p)
        let baseURL = try APIClient(base: base).baseURL
        guard href.hasPrefix("/docs/"), let url = URL(string: href, relativeTo: baseURL)?.absoluteURL else {
            throw HubError.invalidPath
        }
        return url
    }
}
