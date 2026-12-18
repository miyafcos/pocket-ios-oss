import Foundation
import Observation

/// Copies are never input. Another room can still be on screen when a POST finishes.
@MainActor @Observable final class TalkFailedDrafts {
    struct Entry: Codable, Identifiable {
        let id: String
        let text: String
        let unconfirmed: Bool
        var savedAt: Date?
    }
    private static let prefix = "talk.native.failed:"
    private static let active = NSMapTable<NSString, TalkFailedDrafts>.strongToWeakObjects()
    static func open(base: String, sessionID: String) -> TalkFailedDrafts {
        let key = prefix + "\(base):\(sessionID)"
        if let shared = active.object(forKey: key as NSString) { return shared }
        let copies = TalkFailedDrafts(key: key)
        active.setObject(copies, forKey: key as NSString)
        pruneClosedRooms()
        return copies
    }

    // Scan at most once a day. Open rooms may still reconcile a late receipt.
    private static func pruneClosedRooms() {
        let defaults = UserDefaults.standard, now = Date.now
        let marker = "talk.native.failedLastPrune"
        let day: TimeInterval = 86_400
        if let last = defaults.object(forKey: marker) as? Date, (0..<day).contains(now.timeIntervalSince(last)) { return }
        let cutoff = now.addingTimeInterval(-7 * day)
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
            guard active.object(forKey: key as NSString) == nil, let data = value as? Data,
                  var copies = try? JSONDecoder().decode([Entry].self, from: data) else { continue }
            let count = copies.count
            copies.removeAll { ($0.savedAt ?? now) < cutoff }
            // Older versions saved no dates. Give those copies a full week from migration.
            let undated = copies.indices.filter { copies[$0].savedAt == nil }
            guard count != copies.count || !undated.isEmpty else { continue }
            for i in undated { copies[i].savedAt = now }
            save(copies, key: key)
        }
        defaults.set(now, forKey: marker)
    }

    private let key: String?
    private(set) var entries: [Entry] = []
    init(key: String? = nil) {
        self.key = key
        if let key, let data = UserDefaults.standard.data(forKey: key) {
            entries = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        }
    }
    // The visible editor is free for the next message while the saved
    // string still belongs to the unsent one. Other live views share this
    // owner. After process termination there is no owner, so the ordinary
    // draft reader restores the original text.
    // One edit counter per live base + session, shared even after the
    // preflight owner is released at POST. Typing then erasing counts too.
    private(set) var editorRevision = 0
    func edited() { editorRevision += 1 }

    @ObservationIgnored private var checking: Entry?
    @ObservationIgnored private var displaced: [Entry] = []
    var checkingDraft: Bool { checking != nil }
    func editorChanged(during id: String) -> Bool { displaced.contains { $0.id == id } }

    func beginCheck(id: String, text: String) {
        guard key != nil, !text.isEmpty else { return }
        checking = Entry(id: id, text: text, unconfirmed: false, savedAt: .now)
    }

    func saveEditor(_ value: String, draftKey: String) {
        if let checking {
            guard !value.isEmpty else { return }
            // Save the old text as a recoverable copy before replacing the
            // draft. Do not offer it as a failure while this process checks it.
            displaced.insert(checking, at: 0)
            self.checking = nil
            save()
        }
        UserDefaults.standard.set(value, forKey: draftKey)
    }

    func finishCheck(id: String, draftKey: String) {
        if let checking, checking.id == id {
            self.checking = nil
            if UserDefaults.standard.string(forKey: draftKey) == checking.text {
                UserDefaults.standard.set("", forKey: draftKey)
            }
        }
        if let index = displaced.firstIndex(where: { $0.id == id }) {
            displaced.remove(at: index)
            save()
        }
    }

    func keep(id: String, text: String, unconfirmed: Bool) {
        entries.removeAll { $0.id == id }
        entries.insert(.init(id: id, text: text, unconfirmed: unconfirmed, savedAt: .now), at: 0)
        save()
    }
    func remove(_ id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        save()
    }
    private func save() {
        guard let key else { return }
        let ids = Set(entries.map(\.id))
        Self.save(entries + displaced.filter { !ids.contains($0.id) }, key: key)
    }
    private static func save(_ entries: [Entry], key: String) {
        if entries.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: key) }
    }
}

struct TalkLocalMessage: Identifiable, Sendable {
    let id: String
    var text: String
    var createdAt: Date
    var watermark: Int
    var originCursor: Int?
    var status = "sending"
    var reservationID: String?
    /// Why the PC holds a reserved send (the server's reserveReason).
    var waitReason: String?
    /// The PC already wrote it and is confirming it from the transcript: it
    /// cannot be called back any more.
    var confirming = false
    var dryRun: Bool
    var ambiguous = false
    var conflicted = false
    var reasonLine: String?
    var retryBlocked = false
    var agyIdentity: TalkAgyIdentity? = nil
    var terminalTarget: TalkTerminalTarget?
    var terminalSession: String?
    var destination: TalkConversationIdentity?
    var dispatched = true
    // The server took the line while the seat was busy with something else
    // (`seat: "working"`, 2026-09-16): it is delivered, and will be read once
    // the seat looks up. An older server never says this.
    var seatWorking = false
    var stage = 1
    var reachedAt: [Int: Date]
    var toolCount = 0
    var lastMotionAt: Date
    init(text: String, watermark: Int, dryRun: Bool, now: Date = .now, agyIdentity: TalkAgyIdentity? = nil,
         id: String = UUID().uuidString) {
        self.id = id; self.text = text; self.watermark = watermark; self.dryRun = dryRun
        self.agyIdentity = agyIdentity
        createdAt = now; lastMotionAt = now; reachedAt = [1: now]
    }
    mutating func advance(_ next: Int, at: Date = .now) {
        guard next > stage else { return }
        for step in (stage + 1)...next { reachedAt[step] = at }
        stage = next; lastMotionAt = at
    }
    mutating func reconcile(_ events: [TalkEvent], pane: TalkPane, activity: TalkActivity?, now: Date = .now) {
        reconcile(events, working: TalkActivity.thinking(pane: pane, activity: activity), now: now)
    }
    mutating func reconcile(_ events: [TalkEvent], working: Bool, now: Date = .now) {
        // Antigravity requires a receipt from the server, even if another
        // client wrote the same line into this conversation.
        guard dispatched, !dryRun, stage < 4, agyIdentity == nil || status == "delivered" else { return }
        if originCursor == nil {
            let own = events.filter { $0.role == "user" && TalkSentText.same($0.text, text) && ($0.cursor ?? 0) > watermark }
            if own.count == 1 { originCursor = own[0].cursor; status = "delivered"; ambiguous = false; reasonLine = nil; advance(2, at: now) }
            // ccpocket's conflict rule (docs/design/network-resilience-sync.md
            // 衝突判定ルール): another person's line landed on the seat after this
            // one was written, so resending would interrupt a turn in progress.
            else if events.contains(where: { $0.role == "user" && !TalkSentText.same($0.text, text) && ($0.cursor ?? 0) > watermark }) {
                conflicted = true
            }
        }
        guard let originCursor else { return } // Do not assign unrelated assistant work to this send.
        let later = events.filter { ($0.cursor ?? 0) > originCursor }
        let tools = later.reduce(0) { $0 + $1.toolCount }
        if tools > toolCount { lastMotionAt = now; toolCount = tools }
        if working || tools > 0 { advance(3, at: now) }
        if later.contains(where: { $0.role == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            advance(4, at: now)
        }
    }
    // A retry re-POSTs the same text, so it is only offered when the failure
    // proves nothing reached the seat: the connection never opened (`ambiguous`
    // is false) and the room has not moved on since (`conflicted` is false).
    var retryAllowed: Bool { status == "sendFailed" && !ambiguous && !conflicted && !retryBlocked }
    /// 送信中: the bubble is drawn faded until the PC has it.
    var waiting: Bool { status == "sending" || status == "reserved" }
    /// A send the PC still holds back can be stopped; one already written cannot.
    var canStop: Bool { status == "reserved" && reservationID != nil && !confirming && !dryRun }
}
/// A send with a photo carries the picture's path on its own line; Claude records
/// it as "[Image #1]" with an "[Image: source: ...]" block (2026-12-10). Both sides
/// are compared without those, and without spacing.
enum TalkSentText {
    private static let imagePathLine = try! NSRegularExpression(
        pattern: #"^\s*(?:[A-Za-z]:[\\/]|/)\S.*\.(?:png|jpe?g|gif|webp|heic|heif)\s*$"#,
        options: [.caseInsensitive])
    private static let imageToken = try! NSRegularExpression(pattern: #"\[Image(?: #\d+|: source: [^\]\n]*)\]"#)
    static func key(_ text: String) -> String {
        let kept = text.components(separatedBy: "\n").filter { line in
            imagePathLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil
        }.joined(separator: "\n")
        let stripped = imageToken.stringByReplacingMatches(
            in: kept, range: NSRange(kept.startIndex..., in: kept), withTemplate: " ")
        return stripped.components(separatedBy: .whitespacesAndNewlines).joined()
    }
    static func same(_ recorded: String, _ sent: String) -> Bool {
        recorded == sent || key(recorded) == key(sent)
    }
}
enum TalkFailure {
    // Codes where the POST provably never reached the seat: the connection was
    // refused, the host never resolved, or the phone had no path out. Anything
    // else (a timeout, a dropped connection mid-flight, a 5xx) may have been
    // received and acted on, so the send stays ambiguous and is not offered a
    // one-tap retry.
    static let unreachable: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
        .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed,
        .appTransportSecurityRequiresSecureConnection]
    static func ambiguous(_ error: Error) -> Bool {
        switch error {
        case TalkWriteError.response(let status, _): return status >= 500
        case TalkWriteError.serverResponse(let status, let error, _, let code):
            return error == "agyDeliveryUnconfirmed" || code == "agyDeliveryUnconfirmed"
                || status >= 500 && !(status == 503 && error == "bridgeUnavailable") && !(status == 507 && code == "reservationQuota")
        case TalkWriteError.deliveryUnconfirmed: return true
        case TalkWriteError.invalidMessage, TalkWriteError.forbidden: return false
        default: break
        }
        if let url = error as? URLError { return !unreachable.contains(url.code) }
        return true
    }
}
struct TalkWaitResponse: Decodable, Sendable {
    var events: [TalkEvent]
    var changed: Bool
    var sessionStatus: TalkSessionStatus?
    var agentSessionId: String?
    // Added by the server on 2026-09-16; absent from older servers.
    var pane: TalkPane?
    var retryAfterMs: Int?
    var activity: TalkActivity?
    var reason: String? = nil
    var source: String? = nil
    var agentProcess: String? = nil

    var agent: String? = nil

    var conversation: TalkConversationIdentity {
        TalkConversationIdentity(agent: agent, sessionID: agentSessionId, process: agentProcess)
    }
    var agyIdentity: TalkAgyIdentity { .init(sessionID: agentSessionId, process: agentProcess) }
}
/// The seat's state as the wait answer carries it, built by the same rules as
/// the snapshot's own fields.
struct TalkPane: Decodable, Sendable {
    var status: String?
    var canSend: Bool?
    var screenObserved: Bool?
    var agentStatusStale: Bool?
    var uiState: String? = nil
    var canUpload: Bool? = nil
    var canInterrupt: Bool? = nil
}
enum TalkProgressHistory {
    static let stallSeconds = 90.0 // app.js:484
    static func median(_ durations: [Double]) -> Double? {
        let valid = durations.filter { $0.isFinite && $0 > 0 }.sorted()
        guard valid.count >= 3 else { return nil } // app.js:5781
        let mid = valid.count / 2
        return valid.count.isMultiple(of: 2) ? (valid[mid - 1] + valid[mid]) / 2 : valid[mid]
    }
}
// CC Pocket backs a lost connection off as 2^n seconds capped at 30
// (bridge_service.dart `_scheduleReconnect`). Ours keeps the ladder and adds the
// jitter the original lacks, so a flapping tailnet is not retried in lockstep.
struct TalkBackoff: Sendable {
    static let first = 3.0
    static let cap = 30.0
    private(set) var attempt = 0
    mutating func reset() { attempt = 0 }
    mutating func next(jitter: Double = Double.random(in: 0...1)) -> Double {
        attempt += 1
        let step = min(Self.cap, Self.first * pow(2, Double(attempt - 1)))
        return step + min(3, step / 4) * jitter
    }
}
enum TalkPolling {
    static let waitTimeout = 25
    static func askInterval(status: String?) -> Double { status == "attention" ? 3 : 6 } // app.js:534,7370
    // With the seat's state on the wait answer, only questions and reservations
    // are polled: often while something is waiting on them, rarely otherwise.
    static func ancillaryInterval(status: String?, pendingReservations: Bool) -> Double {
        status == "attention" || pendingReservations ? 3 : 15
    }
}
