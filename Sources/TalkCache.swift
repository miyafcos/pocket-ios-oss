import Foundation
import os

// Borrowed from CC Pocket (MIT, K9i-0/ccpocket @ a505794):
// docs/design/network-resilience-sync.md "Phase 1: アプリ側 timeline cache".
// Re-entering a room paints the conversation that was on screen last time,
// instead of an empty list, and the first server snapshot then owns the order.
// The server stays the single source of truth: a cached room cannot be sent to
// until its own snapshot arrives (`loaded` is not set from the cache).
struct TalkCache: Sendable {
    static let limit = 60
    static let lifetime: TimeInterval = 14 * 24 * 3600
    let base: String
    let sessionID: String
    let directory: URL?

    init(base: String, sessionID: String, directory: URL? = TalkCache.defaultDirectory) {
        self.base = base; self.sessionID = sessionID; self.directory = directory
    }
    static var defaultDirectory: URL? {
        try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("talk-timeline", isDirectory: true)
    }
    // Neither the base URL nor a session id is safe as a file name; a stable
    // digest keeps one file per room across launches.
    static func digest(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    var file: URL? { directory?.appendingPathComponent(Self.digest("\(base)\u{0}\(sessionID)") + ".json") }

    /// When the room was last written to disk, which is how old the history is.
    func savedAt() -> Date? {
        guard let file else { return nil }
        return (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    struct Record: Codable, Sendable {
        var events: [TalkEvent]
        var agent: String?
        var agentSessionID: String?
        var source: String?

        var agentProcess: String?

        var conversation: TalkConversationIdentity {
            TalkConversationIdentity(agent: agent, sessionID: agentSessionID, process: agentProcess)
        }

        func matches(_ response: TalkResponse) -> Bool {
            // A stored copy needs a positive ID, even if two live reads of
            // a Claude room can be identified by the route alone.
            conversation.sessionID != nil && conversation.match(response.conversation) == .same
                && source == response.source
        }
    }
    func loadRecord() -> Record? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        if let record = try? JSONDecoder().decode(Record.self, from: data) { return record }
        guard let events = try? JSONDecoder().decode([TalkEvent].self, from: data) else { return nil }
        return Record(events: events)
    }
    func load() -> [TalkEvent] { loadRecord()?.events ?? [] }
    // Only outstanding warm reads need a slot. Any foreground write to the
    // same file retires its slot, even if the room has closed by receipt time.
    private static let warming = OSAllocatedUnfairLock(initialState: [URL: UUID]())
    func beginWarm() -> UUID {
        let id = UUID()
        if let file { Self.warming.withLock { $0[file] = id } }
        return id
    }
    func endWarm(_ id: UUID) {
        guard let file else { return }
        Self.warming.withLock { if $0[file] == id { $0[file] = nil } }
    }
    @discardableResult func save(_ events: [TalkEvent], snapshot: TalkResponse? = nil, warmID: UUID? = nil) -> Bool {
        guard let directory, let file else { return false }
        if warmID != nil, let snapshot, let previous = loadRecord(), previous.matches(snapshot),
           let last = previous.events.compactMap(\.cursor).max(),
           (events.compactMap(\.cursor).max() ?? -1) < last { return false }
        let record = Record(events: Array(events.suffix(Self.limit)), agent: snapshot?.agent,
                            agentSessionID: snapshot?.agentSessionId, source: snapshot?.source,
                            agentProcess: snapshot?.agentProcess)
        guard let data = try? JSONEncoder().encode(record) else { return false }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Check and commit together. A response losing the race cannot write
        // between the room's save and its invalidation of the warm read.
        return Self.warming.withLock { pending in
            if let warmID {
                guard pending[file] == warmID, !TalkCacheKeeper.openRooms.contains(sessionID) else { return false }
            }
            pending[file] = nil
            do { try data.write(to: file, options: .atomic); return true }
            catch { return false }
        }
    }
    // Rooms that were not opened for a fortnight stop paying for disk.
    func prune(now: Date = .now) {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(at: directory,
                  includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in names {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if now.timeIntervalSince(modified ?? now) > Self.lifetime { try? FileManager.default.removeItem(at: url) }
        }
    }
}
