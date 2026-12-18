import Foundation

enum SeatRole: String, Sendable { case talk, work, job, file }

enum HomeTab: String, Hashable {
    case activity, pc
    var title: String {
        switch self {
        case .activity: "アクティビティ"
        case .pc: PCStatusCopy.title
        }
    }
}

enum ConversationFolder: String, CaseIterable, Identifiable {
    case all, attention, moving, background
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "すべて"
        case .attention: "要対応"
        case .moving: "作業中"
        case .background: "裏"
        }
    }
}

struct ActivityEvent: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var at: Double
    var kind: String
    var tabIds: [String]
    var rootTabId: String?
    var text: String

    var kindLabel: String {
        switch kind {
        case "report": "報告"
        case "question": "返事待ち"
        case "start": "作業を始めた"
        case "done": "作業を終えた"
        case "limit": "上限"
        default: kind
        }
    }
}

struct ActivityPage: Decodable, Sendable {
    var events: [ActivityEvent]
    var hasMore: Bool
    var generatedAt: OutputTime?
    var generation: Double? {
        switch generatedAt {
        case .milliseconds(let time): time
        case .text(let value): Situation.parseDate(value).map { $0.timeIntervalSince1970 * 1000 }
        default: nil
        }
    }
}

/// Keeps the visible head still while the reader is touching or reading below it.
struct ActivityFeed: Sendable {
    private(set) var events: [ActivityEvent] = []
    private(set) var pending: ActivityPage?
    private(set) var hasMore = false
    private(set) var generation: Double?
    var atTop = true
    var interacting = false
    var newCount: Int {
        let ids = Set(events.map(\.id))
        return Set(pending?.events.map(\.id) ?? []).subtracting(ids).count
    }
    mutating func receive(_ page: ActivityPage) {
        if let received = page.generation, let generation, received < generation { return }
        generation = page.generation ?? generation
        var page = page
        // A restart can publish a timestamped empty head before the first scan.
        // Keep unread events too, without postponing expiry at the day boundary.
        if page.events.isEmpty, let time = page.generation, let pending {
            page.events = Self.merge([], pending.events, asOf: time)
            if !page.events.isEmpty { page.hasMore = pending.hasMore }
        }
        if !interacting && atTop {
            mergeHead(page)
        } else {
            pending = page
        }
    }
    mutating func release() {
        guard !interacting, atTop, let pending else { return }
        mergeHead(pending)
    }
    mutating func showNew() {
        atTop = true
        guard let pending else { return }
        mergeHead(pending)
    }
    mutating func append(_ page: ActivityPage) {
        events = Self.merge(events, page.events, asOf: generation)
        hasMore = page.hasMore
    }
    private mutating func mergeHead(_ page: ActivityPage) {
        events = mergingHead(page)
        // Once older pages have been exhausted, refreshing the head must not
        // re-enable an already-exhausted cursor.
        if events.isEmpty || pending == nil && generation == nil { hasMore = page.hasMore }
        else if events.count <= page.events.count { hasMore = page.hasMore }
        pending = nil
    }
    func mergingHead(_ page: ActivityPage) -> [ActivityEvent] {
        // Explicit legacy resets have no time. A dated head can only prove expiry.
        if page.events.isEmpty && !page.hasMore && page.generation == nil { return [] }
        return Self.merge(page.events, events, asOf: page.generation ?? generation)
    }
    static func merge(_ head: [ActivityEvent], _ tail: [ActivityEvent], asOf time: Double? = nil) -> [ActivityEvent] {
        var seen = Set<String>()
        let cutoff = time.map { $0 - 86_400_000 } ?? -.infinity
        return (head + tail).filter { $0.at.isFinite && $0.at >= cutoff && seen.insert($0.id).inserted }
            .sorted { $0.at == $1.at ? $0.id < $1.id : $0.at > $1.at }
    }
}

enum ConversationRevealRules {
    static func shouldClear(received: String?, pending: String?) -> Bool {
        received != nil && received == pending
    }
}

enum ConversationSeatState: Equatable, Sendable {
    case working, waiting, review, idle, unobserved, stopped
}

/// Facts shared by conversation previews and the read-only desktop. A nil
/// result lets older conversation feeds fall back to their preview line.
enum SessionSeatFacts {
    static func hasNoProcess(_ tab: SessionRow) -> Bool {
        tab.processStatusReason == "no_live_pty_session"
            || ["closed", "exited", "dead"].contains(tab.lifecycle ?? "")
    }

    static func canonicalState(_ tab: SessionRow) -> ConversationSeatState? {
        if hasNoProcess(tab) { return .stopped }
        if let canonical = tab.uiState {
            if Situation.displayStatus(tab) == "unobserved" { return .unobserved }
            switch canonical {
            case "working": return .working
            case "waiting": return .waiting
            case "done": return .review
            case "idle": return .idle
            case "stopped", "closed", "exited": return .stopped
            default: return .unobserved
            }
        }
        if ["stopped", "closed", "exited", "dead"].contains(tab.status ?? "") && Situation.displayStatus(tab) != "unobserved" {
            return .stopped
        }
        return nil
    }
}

struct ConversationSeat: Identifiable, Sendable {
    var entry: SituationEntry
    var role: SeatRole
    var line: PreviewLine?
    var childIDs: [String]
    var rootID: String?
    var now: Double
    var id: String { entry.id }
    var tab: SessionRow { entry.tab }
    var name: String { SessionPreview.name(tab) }
    var state: ConversationSeatState {
        if let canonical = SessionSeatFacts.canonicalState(tab) { return canonical }
        if let turn = line?.turn {
            if turn == "in_turn" { return .working }
            if turn == "asking" { return .waiting }
            if turn == "ended", !(line?.question?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) { return .waiting }
            if Situation.displayStatus(tab) == "attention" { return .waiting }
            return Situation.displayStatus(tab) == "unobserved" ? .unobserved : .idle
        }
        switch Situation.displayStatus(tab) {
        case "working": return Situation.situationGroup(tab, now: now) == .working ? .working : .idle
        case "attention": return .waiting
        case "idle": return .idle
        case "unobserved": return .unobserved
        default: return .stopped
        }
    }
    var working: Bool { state == .working }
    var needsAttention: Bool { state == .waiting }
    var needsReview: Bool { state == .review }
    var needsAction: Bool { needsAttention || needsReview }
    var attentionLabel: String { needsReview ? "要確認" : "返事待ち" }
    var question: String {
        guard needsAction else { return "" }
        if needsReview || line?.turn == "asking" || Situation.displayStatus(tab) == "attention" { return line?.text ?? "" }
        return line?.question ?? line?.text ?? ""
    }
    var lastAt: Double? { line?.turnEndedAt ?? Situation.situationTime(tab) ?? line?.turnAt }
    var startedAt: Double? { line?.turnStartedAt ?? line?.turnAt ?? Situation.situationTime(tab) }
    var endedAt: Double? { line?.turnEndedAt ?? line?.turnAt ?? Situation.situationTime(tab) }
}

struct ConversationSnapshot: Sendable {
    var seats: [ConversationSeat]
    var byTab: [String: ConversationSeat]
    let now: Double
    private let excludedTabIDs: Set<String>

    init(_ overview: Overview?, lines: [String: PreviewLine], now: Double, roles: [String: SeatRole] = [:],
         excludingTabIDs: Set<String> = [], names: [String: String] = [:]) {
        self.now = now
        excludedTabIDs = excludingTabIDs
        var entries: [SituationEntry] = []
        var seen = Set<String>()
        for workspace in overview?.rows ?? [] {
            for (paneIndex, pane) in (workspace.panes ?? []).enumerated() {
                for (tabIndex, original) in (pane.tabs ?? []).enumerated() {
                    if let id = original.tabId, excludingTabIDs.contains(id) { continue }
                    // A rename the phone has sent shows at once, before the server's list agrees.
                    var tab = original
                    if let id = tab.tabId, let name = names[id] { tab = SessionPreview.renamed(tab, to: name) }
                    let id = tab.tabId.map { "tab:\($0)" }
                        ?? "\(workspace.id):\(pane.paneId ?? String(paneIndex)):\(SessionPreview.key(tab) ?? String(tabIndex))"
                    if seen.insert(id).inserted {
                        entries.append(SituationEntry(id: id, workspaceName: workspace.name ?? "", tab: tab))
                    }
                }
            }
        }
        let tabs = Dictionary(entries.compactMap { entry in entry.tab.tabId.map { ($0, entry.tab) } },
                              uniquingKeysWith: { first, _ in first })
        func root(_ tab: SessionRow) -> String? {
            if let root = tab.rootTabId, tabs[root] != nil { return root }
            var current = tab
            var visited = Set<String>()
            while let parent = current.parentTabId, let next = tabs[parent], visited.insert(parent).inserted {
                current = next
            }
            return current.tabId
        }
        var children: [String: [String]] = [:]
        for entry in entries {
            guard let id = entry.tab.tabId else { continue }
            var ancestors = Set<String>()
            var parent = entry.tab.parentTabId
            while let next = parent, next != id, ancestors.insert(next).inserted {
                parent = tabs[next]?.parentTabId
            }
            if let root = root(entry.tab), root != id { ancestors.insert(root) }
            for ancestor in ancestors { children[ancestor, default: []].append(id) }
        }
        seats = entries.map { entry in
            let tab = entry.tab
            let role = tab.tabId.flatMap { roles[$0] } ?? Self.role(tab)
            let line = SessionPreview.key(tab).flatMap { lines[$0] } ?? tab.tabId.flatMap { lines[$0] }
            return ConversationSeat(entry: entry, role: role, line: line,
                                    childIDs: tab.tabId.flatMap { children[$0] } ?? [], rootID: root(tab), now: now)
        }
        byTab = Dictionary(seats.compactMap { seat in seat.tab.tabId.map { ($0, seat) } },
                           uniquingKeysWith: { first, _ in first })
    }
    static func role(_ tab: SessionRow) -> SeatRole {
        if tab.role == "background" { return .work }
        if let role = tab.role.flatMap(SeatRole.init(rawValue:)) { return role }
        return ["web", "browser", "file", "document"].contains(tab.kind ?? tab.type ?? "") ? .file : .talk
    }
    var talks: [ConversationSeat] { seats.filter { $0.role == .talk } }
    var background: [ConversationSeat] { seats.filter { $0.role == .work || $0.role == .job } }
    func children(_ seat: ConversationSeat) -> [ConversationSeat] { seat.childIDs.compactMap { byTab[$0] } }
    func orderedChildren(_ seat: ConversationSeat) -> [ConversationSeat] {
        children(seat).sorted { a, b in
            if a.working != b.working { return a.working }
            let at = a.working ? (a.startedAt ?? now) : -(a.endedAt ?? 0)
            let bt = b.working ? (b.startedAt ?? now) : -(b.endedAt ?? 0)
            return at == bt ? a.id < b.id : at < bt
        }
    }
    func workingChildren(_ seat: ConversationSeat) -> [ConversationSeat] { children(seat).filter(\.working) }
    func moving(_ seat: ConversationSeat) -> Bool { seat.working || !workingChildren(seat).isEmpty }
    var movingTalks: [ConversationSeat] { talks.filter(moving) }
    var attention: [ConversationSeat] {
        seats.filter { $0.role != .file && $0.needsAttention }.sorted {
            ($0.endedAt ?? 0) == ($1.endedAt ?? 0) ? $0.id < $1.id : ($0.endedAt ?? 0) > ($1.endedAt ?? 0)
        }
    }
    var actionSeats: [ConversationSeat] {
        attention + seats.filter { $0.role != .file && $0.needsReview }.sorted {
            ($0.endedAt ?? 0) == ($1.endedAt ?? 0) ? $0.id < $1.id : ($0.endedAt ?? 0) > ($1.endedAt ?? 0)
        }
    }
    func attentionChildren(_ seat: ConversationSeat) -> [ConversationSeat] { children(seat).filter(\.needsAttention) }
    var backgroundWorkingCount: Int { background.filter(\.working).count }
    func count(_ folder: ConversationFolder) -> Int {
        switch folder {
        case .all: talks.count
        case .attention: actionSeats.count
        case .moving: movingTalks.count
        case .background: background.count
        }
    }
    func ordered(_ folder: ConversationFolder, pinned: Set<String> = [], query: String = "") -> [ConversationSeat] {
        let candidates: [ConversationSeat]
        switch folder {
        case .all: candidates = talks
        case .attention: candidates = actionSeats
        case .moving: candidates = movingTalks
        case .background: candidates = background
        }
        return candidates.enumerated().filter { _, seat in
            Situation.matches(seat.entry, query: query,
                preview: seat.name + " " + (seat.line?.text ?? "") + " " + seat.question)
        }.sorted { a, b in
            let ap = pinned.contains(a.element.id), bp = pinned.contains(b.element.id)
            if ap != bp { return ap }
            let at = a.element.working ? now : (a.element.lastAt ?? 0)
            let bt = b.element.working ? now : (b.element.lastAt ?? 0)
            return at == bt ? a.offset < b.offset : at > bt
        }.map(\.element)
    }
    func visibleEvents(_ events: [ActivityEvent]) -> [ActivityEvent] {
        var seen = Set<String>()
        return ActivityFeed.merge(events, []).compactMap { event in
            var copy = event
            copy.tabIds = event.tabIds.filter { tabID in
                guard !excludedTabIDs.contains(tabID) else { return false }
                guard byTab[tabID]?.role != .job && byTab[tabID]?.role != .file else { return false }
                let key = byTab[tabID].flatMap { SessionPreview.key($0.tab) }.map { "session:\($0)" } ?? "tab:\(tabID)"
                return seen.insert(key).inserted
            }
            // rootTabId in a group describes its first member, which may just have disappeared.
            if event.tabIds.count > 1, copy.tabIds.count == 1, let id = copy.tabIds.first {
                copy.rootTabId = byTab[id]?.rootID
            }
            return copy.tabIds.isEmpty ? nil : copy
        }
    }
    func visibleNewEventCount(_ feed: ActivityFeed) -> Int {
        guard let pending = feed.pending else { return 0 }
        let known = Set(visibleEvents(feed.events).map(\.id))
        let updated = visibleEvents(feed.mergingHead(pending))
        return Set(updated.map(\.id)).subtracting(known).count
    }
    func eventDestination(_ tabID: String) -> Destination? {
        byTab[tabID].flatMap { Destination.tab($0.tab) }
    }
    // A limit shared by one talk and its own workers can name that talk
    // explicitly. The event's root alone may describe a deduplicated member.
    func limitTalk(_ event: ActivityEvent) -> ConversationSeat? {
        guard event.kind == "limit", event.tabIds.count > 1,
              let id = event.rootTabId, event.tabIds.contains(id),
              let root = byTab[id], root.role == .talk, root.rootID == id,
              case .talk = eventDestination(id),
              event.tabIds.allSatisfy({ $0 == id || (byTab[$0]?.role == .work && byTab[$0]?.rootID == id) })
        else { return nil }
        return root
    }
    func singleEventSeat(_ event: ActivityEvent) -> ConversationSeat? {
        guard event.tabIds.count == 1, let id = event.tabIds.first else { return nil }
        return byTab[id]
    }
    func eventName(_ event: ActivityEvent) -> String {
        let members = event.tabIds.compactMap { byTab[$0] }
        if event.tabIds.count > 1 {
            let agents = Set(members.map { SessionPreview.agentMark($0.tab) })
            let agent = agents == ["CC"] ? "Claude" : agents == ["CX"] ? "Codex" : "会話"
            let names = event.tabIds.map { byTab[$0]?.name ?? "終了した席" }.joined(separator: "・")
            return "\(agent) \(event.tabIds.count) 席 (\(names))"
        }
        guard let first = members.first else { return "終了した席" }
        if let root = eventParent(event) { return root.name + " › " + first.name }
        return first.name
    }
    /// The parent a background seat's event belongs to; the feed shows the
    /// event as that parent's child instead of as a seat of its own.
    func eventParent(_ event: ActivityEvent) -> ConversationSeat? {
        guard event.tabIds.count == 1, let first = byTab[event.tabIds[0]], first.role == .work,
              let rootID = event.rootTabId ?? first.rootID,
              let root = byTab[rootID], root.id != first.id else { return nil }
        return root
    }
}

enum ActivityTime {
    static func elapsed(from at: Double?, now: Double) -> String {
        guard let at, OutputTime.integer(at) != nil else { return "1分未満" }
        let minutes = Int(max(0, floor((now - at) / 60000)))
        if minutes < 1 { return "1分未満" }
        if minutes < 60 { return "\(minutes)分" }
        return "\(minutes / 60)時間\(minutes % 60)分"
    }
    static func ago(from at: Double?, now: Double) -> String {
        guard let at, OutputTime.integer(at) != nil else { return "" }
        let minutes = Int(max(0, floor((now - at) / 60000)))
        if minutes < 1 { return "たった今" }
        if minutes < 60 { return "\(minutes)分前" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)時間前" : "\(hours / 24)日前"
    }
    static func timestamp(_ at: Double?, now: Double, timeZone: TimeZone = .current) -> String {
        guard let at, OutputTime.integer(at) != nil else { return "" }
        let date = Date(timeIntervalSince1970: at / 1000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let values = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", values.hour ?? 0, values.minute ?? 0)
        return calendar.isDate(date, inSameDayAs: Date(timeIntervalSince1970: now / 1000))
            ? time : "\(values.month ?? 0)/\(values.day ?? 0) " + time
    }
}
