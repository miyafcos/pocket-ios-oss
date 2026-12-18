import Foundation
import Observation
import SwiftUI
import UIKit
import os

// A monotonic limit for the whole preflight. HTTP timeouts alone reset on
// every GET and can also outlive a redirect or a late delegate callback.
struct TalkReadDeadline: Sendable {
    let end: ContinuousClock.Instant
    init(seconds: Double = 3) { end = .now + .seconds(seconds) }
    init(end: ContinuousClock.Instant) { self.end = end }
    var live: Bool { !Task.isCancelled && ContinuousClock.now < end }
    func timeout() throws -> TimeInterval {
        let left = ContinuousClock.now.duration(to: end).components
        let seconds = Double(left.seconds) + Double(left.attoseconds) / 1e18
        guard live, seconds > 0 else { throw TalkComposerScreen.PromptIssue.expired }
        return min(3, seconds)
    }
    // Includes the desk's five-second screen cache and one-second index.
    static func composer() -> Self { Self(seconds: 10) }
    // At most one explicit, pre-write CSRF refusal can require another
    // independent recapture. Neither pass can spend the other's full budget.
    static func write() -> Self { Self(seconds: 18) }
    var pass: Self { Self(end: min(end, Self.composer().end)) }
}

struct TalkReadClient: Sendable {
    let base: String
    var session: URLSession = TalkSession.shared
    var waitForDesk: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func checked<T: Decodable & Sendable>(_ endpoint: String, query: [URLQueryItem] = [],
                                         as: T.Type = T.self, deadline: TalkReadDeadline,
                                         valid: @escaping @MainActor @Sendable () -> Bool) async throws -> T {
        let result = try await timed(endpoint, query: query, as: T.self, timeout: deadline.timeout(),
                                     beforeRead: { deadline.live && valid() })
        guard deadline.live else { throw TalkComposerScreen.PromptIssue.expired }
        guard await valid() else { throw TalkComposerScreen.PromptIssue.changed }
        return result.value
    }

    func request(_ endpoint: String, query: [URLQueryItem] = []) throws -> URLRequest {
        let api = try APIClient(base: base)
        var parts = URLComponents(url: api.baseURL.appendingPathComponent("api").appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.setPocketQuery(query) }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = "GET"; request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        return PocketDevice.request(request)
    }
    func get<T: Decodable & Sendable>(_ endpoint: String, query: [URLQueryItem] = [],
                                     as: T.Type = T.self, timeout: TimeInterval = 30) async throws -> T {
        try await timed(endpoint, query: query, as: T.self, timeout: timeout).value
    }
    func timed<T: Decodable & Sendable>(_ endpoint: String, query: [URLQueryItem] = [],
                                       as: T.Type = T.self, timeout: TimeInterval = 30,
                                       beforeRead: (@MainActor @Sendable () -> Bool)? = nil) async throws -> (value: T, receivedAt: Double) {
        if endpoint.hasPrefix("talk/") { await MainActor.run { ConnectionMonitor.shared.winReadBegan() } }
        var request = try request(endpoint, query: query)
        request.timeoutInterval = timeout
        if let beforeRead, await !beforeRead() { throw CancellationError() }
        let (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared)
        let receivedAt = ProcessInfo.processInfo.systemUptime
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        if endpoint.hasPrefix("talk/") { await MainActor.run { ConnectionMonitor.shared.winAnswered(status: response.statusCode) } }
        guard (200..<300).contains(response.statusCode) else {
            if endpoint.hasPrefix("talk/"),
               let server = ClientError.serverResponse(status: response.statusCode, data: data) {
                throw server
            }
            throw ClientError.http(response.statusCode)
        }
        return (try JSONDecoder().decode(T.self, from: data), receivedAt)
    }
}
// Shared by ordinary text, explicit return from the PC, header commands
// and launch follow-ups. No authorization obtained here survives a retry.
@MainActor struct TalkComposerCheck {
    typealias Issue = TalkComposerScreen.PromptIssue
    let client: TalkReadClient
    let sessionID: String
    let room: TalkAnswerRoom
    let deadline: TalkReadDeadline
    let allowed: @MainActor @Sendable () -> Bool

    func read(_ proof: TalkSelectionRead, previous: TalkResponse?, expectedTerminal: String?, requireIdle: Bool = false,
              expectedTab: String? = nil, emptyHistory: Bool = true,
              approved: TalkComposerScreen.Capture? = nil) async throws -> TalkAskResponse {
        let path = "talk/\(sessionID)"
        let generation = room.version, key = room.keyRevision
        let valid: @MainActor @Sendable () -> Bool = {
            allowed() && room.version == generation && room.keyRevision == key && !room.keyBusy && deadline.live
        }
        guard valid() else { throw Issue.changed }
        let codex = previous?.agent == "codex"
        func snapshot() async throws -> TalkComposerScreen {
            let page = try await client.checked(path, query: [.init(name: "limit", value: "1")],
                                                as: TalkComposerScreen.self, deadline: deadline, valid: valid)
            let talk = page.talk
            guard valid(), talk.agent == (codex ? "codex" : "claude"), talk.offersSend,
                  talk.targetValid, talk.terminalTarget == previous?.terminalTarget,
                  !codex || talk.terminalSessionId == sessionID,
                  previous.map({ codex ? $0.conversation == talk.conversation :
                                    $0.conversation.match(talk.conversation) == .same }) ?? true,
                  expectedTerminal == nil || expectedTerminal == talk.terminalSessionId else { throw Issue.target }
            guard TalkComposerScreen.canInspect(status: talk.status, uiState: talk.uiState,
                                                observed: talk.screenObserved, stale: talk.agentStatusStale)
            else { throw Issue.unreadable }
            return page
        }
        let source = try await snapshot()
        let talk = source.talk
        guard let terminal = talk.terminalSessionId, Destination.validID(terminal) else { throw Issue.target }
        let empty = emptyHistory && talk.events.isEmpty && talk.head.atStart
        func prompt(_ rows: [String], on page: TalkComposerScreen, waiting: Bool) throws -> TalkComposerScreen.Frame {
            if codex { return try TalkComposerScreen.codexPrompt(rows, waiting: waiting || page.waiting) }
            return try TalkComposerScreen.prompt(rows, emptyHistory: empty && page.talk.events.isEmpty && page.talk.head.atStart,
                                          latest: page.talk.events.last, terminalOnly: page.talk.source == "terminal",
                                          waiting: waiting || page.waiting)
        }
        func samePage() async throws -> TalkComposerScreen {
            let next = try await snapshot()
            guard next.talk.conversation == talk.conversation, next.talk.terminalSessionId == terminal,
                  next.talk.source == talk.source, next.pane?.workspaceId == source.pane?.workspaceId,
                  next.pane?.paneId == source.pane?.paneId,
                  !requireIdle || next.talk.status == talk.status else { throw Issue.changed }
            return next
        }
        typealias Inspection = (capture: TalkComposerScreen.Capture, stable: Bool, readAt: Date, hintChanged: Bool)
        func inspect(_ rows: [String], on next: TalkComposerScreen, waiting: Bool, tab: String?,
                     before: TalkComposerScreen.Frame) throws -> Inspection {
            let after = try prompt(rows, on: next, waiting: waiting)
            let capture = TalkComposerScreen.Capture(frame: after, workspace: next.pane?.workspaceId,
                                                    pane: next.pane?.paneId, tab: tab, terminal: terminal,
                                                    source: next.talk.source, waiting: waiting || next.waiting)
            return (capture, before == after, .now, before != after && before.agrees(with: after))
        }
        let confirmFrame: @MainActor (_ afterPoll: Bool) async throws -> Inspection
        switch talk.source {
        case "terminal":
            guard let lines = talk.lines else { throw Issue.unreadable }
            let before = try prompt(lines, on: source, waiting: source.waiting)
            guard !requireIdle || talk.status == "idle" || (empty && TalkFreshStart.parse(lines: lines, agent: "claude")?.awaitingInput == true)
            else { throw Issue.changed }
            // Unlike the desk route this is a direct terminal read. Give a
            // partially drawn question time to settle before sampling again.
            try await client.waitForDesk(.milliseconds(180))
            confirmFrame = { _ in
                let next = try await samePage()
                guard let rows = next.talk.lines, next.pane?.activeTabId == source.pane?.activeTabId
                else { throw Issue.changed }
                return try inspect(rows, on: next, waiting: source.waiting, tab: next.pane?.activeTabId, before: before)
            }
        case "transcript":
            guard let pane = source.pane, Destination.validID(pane.workspaceId), Destination.validID(pane.paneId),
                  !requireIdle || talk.status == "idle" else { throw Issue.target }
            func desk(_ tab: String?) async throws -> DeskPayload {
                var query = [URLQueryItem(name: "workspace", value: pane.workspaceId)]
                if let tab, Destination.validID(tab) { query.append(.init(name: "zoom", value: tab)) }
                let result = try await client.checked("desk", query: query, as: DeskPayload.self,
                                                     deadline: deadline, valid: valid)
                guard valid() else { throw Issue.changed }
                guard result.mycmuxConnected, result.feedConnected else { throw Issue.feed }
                return result
            }
            let initialTab = expectedTab ?? pane.activeTabId
            var display = try await desk(initialTab)
            guard let tab = source.tab(in: display, for: sessionID)?.tabId,
                  expectedTab == nil || tab == expectedTab else { throw Issue.target }
            if tab != initialTab { display = try await desk(tab) }
            func row(in display: DeskPayload, on page: TalkComposerScreen) throws -> SessionRow {
                guard let row = page.tab(in: display, for: sessionID), row.tabId == tab,
                      !requireIdle || row.uiState != "waiting" else { throw Issue.target }
                return row
            }
            // The desk can defer the ninth pane. Zoom the identified tab
            // again after index expiry; do not borrow the front pane's pixels.
            if display.zoom?.tabId == tab && display.zoom?.isWaitingForFirstRead == true {
                try await client.waitForDesk(.milliseconds(1100))
                display = try await desk(tab)
            }
            let first = try row(in: display, on: source)
            let waiting = source.waiting || first.uiState == "waiting"
            let before = try prompt(TalkComposerScreen.rows(in: display.zoom, tab: tab), on: source, waiting: waiting)
            // generatedAt and changed are delivery metadata, not proof of
            // recapture. Without output events /desk can reuse pixels for 5 s.
            // Allow one further index lifetime even if another reader polls it.
            let pause: Duration
            switch first.lastOutputAt {
            case .milliseconds(let time) where (0...1000).contains(display.generatedAt - time):
                pause = .milliseconds(1100)
            default: pause = .milliseconds(6100)
            }
            try await client.waitForDesk(pause)
            guard valid() else { throw Issue.changed }
            // A closed dialog can leave the previous attention status behind.
            // Re-read the conversation too, then verify its tab, frame and /ask.
            confirmFrame = { afterPoll in
                let next = codex || waiting || afterPoll ? try await samePage() : source
                let refreshed = try await desk(tab)
                let last = try row(in: refreshed, on: next)
                let rows = try TalkComposerScreen.rows(in: refreshed.zoom, tab: tab)
                return try inspect(rows, on: next, waiting: waiting || last.uiState == "waiting", tab: tab, before: before)
            }
        default: throw Issue.unreadable
        }
        func lastQuestion(after poll: Int? = nil) async throws -> TalkAskResponse {
            guard valid(), poll == nil || room.readSerial == poll else { throw Issue.changed }
            proof.begin()
            let newest: @MainActor @Sendable () -> Bool = { valid() && proof.current }
            let selection = try await client.checked(path + "/ask", as: TalkAskResponse.self, deadline: deadline, valid: newest)
            guard newest() else { throw Issue.changed }
            room.observe(selection)
            return selection
        }
        var inspection = try await confirmFrame(false)
        // A queue hint can blink on or off. Require two equal consecutive
        // reads even then. An explicit decision never spans a changed frame.
        if inspection.hintChanged, approved == nil {
            try await client.waitForDesk(talk.source == "terminal" ? .milliseconds(180) : .milliseconds(1100))
            let last = try await confirmFrame(false)
            inspection = (last.capture, inspection.capture == last.capture, last.readAt, false)
        }
        let selection: TalkAskResponse
        do {
            selection = try await lastQuestion()
        } catch {
            // Never promote the older /ask response. If a newer poll actually
            // finished clear, revalidate the same input and read /ask once
            // more within the original deadline, before any POST.
            guard valid(), !proof.current, let poll = await proof.newerClearPoll(until: deadline),
                  valid(), room.readSerial == poll else { throw error }
            let latest = try await confirmFrame(true)
            inspection = (latest.capture, inspection.stable && inspection.capture == latest.capture, latest.readAt, false)
            selection = try await lastQuestion(after: poll)
        }
        // The record always wins, including on an explicit send. No user
        // decision is requested until the newest /ask has actually cleared.
        guard selection.permitsOrdinaryInput else { return selection }
        let screen = inspection.capture
        if let approved {
            guard approved.terminal == screen.terminal, approved.source == screen.source,
                  approved.workspace == screen.workspace, approved.pane == screen.pane,
                  approved.tab == screen.tab else { throw Issue.target }
        }
        if !inspection.stable || (approved != nil && approved != screen) {
            throw Issue.review(.init(capture: screen, readAt: inspection.readAt,
                                     reason: "PC の画面が変わりました。入力欄をもう一度確かめてください。"))
        }
        if approved == nil, let reason = screen.frame.reason {
            throw Issue.review(.init(capture: screen, readAt: inspection.readAt, reason: reason))
        }
        return selection
    }
}

@MainActor @Observable final class TalkStore {
    private(set) var sessionID: String
    let base: String
    let client: TalkReadClient
    private(set) var mutations: TalkMutationClient
    private let launchRoom: LaunchTalk?
    var launch: LaunchTalk? {
        guard let launchRoom, !launchRoom.discarded else { return nil }
        return launchRoom
    }
    private let openedFromLaunch: Bool
    private let testingReads: Bool
    private let mirrorState: @MainActor () -> ConnectionState
    private let mirrorBase: String
    private var mirrorBusy = false
    private(set) var mirrorAt: Date?
    private let logger = Logger(subsystem: "dev.miyazaki.pocket", category: "TalkNative")
    private var selectedTarget: TalkTerminalTarget?
    private var hasSelectedTarget = false
    private var targetRefused = false
    private var awaitingNewTarget = false
    private func rejectTerminalTarget() {
        targetRefused = true
        awaitingNewTarget = true
        resetDialogConfirmation()
        scheduleRefresh()
    }
    var newTerminalTarget: TalkTerminalTarget? {
        guard mirrorAt == nil, !awaitingNewTarget, let current = snapshot, current.agent == "codex", current.targetValid,
              let pin = current.terminalTarget, pin.sessionId == sessionID,
              pin != selectedTarget || targetRefused else { return nil }
        return pin
    }
    var terminalNotice: String? {
        guard let current = snapshot, mirrorAt == nil else { return nil }
        if let target = newTerminalTarget {
            return "現在の送り先「\(title)」\n" + target.summary
        }
        guard current.targetValid, !targetRefused,
              current.terminalTarget == nil || current.terminalTarget?.sessionId == sessionID,
              selectedTarget == current.terminalTarget else {
            return "送り先を確かめられません。PC のタブと会話を確かめてから、トークを開き直してください。"
        }
        return nil
    }
    func selectTerminal(_ target: TalkTerminalTarget) {
        guard ownsScreen, newTerminalTarget == target, !asking, !answerRoom.checking,
              !answerRoom.keyBusy, !sending else { return }
        selectedTarget = target
        targetRefused = false
        answerGeneration += 1
        resetDialogConfirmation()
        mutationError = nil
        announce("送り先を選びました。下書きを確かめてから送信してください。")
        scheduleRefresh()
    }

    private func observeLiveTarget(_ value: TalkResponse) {
        guard value.agent == "codex" else { return }
        awaitingNewTarget = false
        if !hasSelectedTarget {
            hasSelectedTarget = true
            selectedTarget = value.targetValid ? value.terminalTarget : nil
            targetRefused = !value.targetValid
        } else if !value.targetValid || selectedTarget != value.terminalTarget {
            targetRefused = true
            resetDialogConfirmation()
        }
    }
    private(set) var snapshot: TalkResponse? {
        didSet {
            // The server's title wins once it agrees, or once the rename request is over and a snapshot arrives.
            if let renamed = renamedTitle, renameSettled || snapshot?.title == renamed { setRenamedTitle(nil) }
            if specNotice != nil, oldValue?.conversation != snapshot?.conversation
                || oldValue?.sessionStatus?.model != snapshot?.sessionStatus?.model
                || oldValue?.sessionStatus?.effort != snapshot?.sessionStatus?.effort {
                specNotice = nil
            }
        }
    }
    /// A name the phone has just given this seat, shown until the server's own title replaces it.
    private(set) var renamedTitle: String?
    private var renameSettled = false
    func setRenamedTitle(_ value: String?) { renamedTitle = value; renameSettled = false }
    /// The rename request has ended: the next snapshot's title is the server's and takes over.
    func renameRequestFinished() { renameSettled = renamedTitle != nil }
    // Row identity survives a partial response. The snapshot and its raw
    // Antigravity expectations remain the only authority for sending.
    private var conversation = TalkConversationIdentity()
    private struct ConversationChange {
        let target: TalkConversationIdentity
        let invalidated: Bool
    }
    private var pendingChange: ConversationChange?
    private var needsFullSnapshot = false
    private var reloadRevision = 0
    private var agyConflictNeedsOverview = false
    struct AgyRecovery {
        let notice: String
        let destination: Destination?
    }
    private(set) var agyRecovery: AgyRecovery?
    private var agyWriteAllowed: Bool {
        snapshot?.agent != "agy" || (ended == nil && !needsFullSnapshot
            && mirrorAt == nil && snapshot?.terminalSessionId == sessionID)
    }
    private var parsedFreshStart: TalkFreshStart?
    var freshScreen: TalkFreshStart? {
        guard snapshot?.source != "transcript", events.isEmpty else { return nil }
        return parsedFreshStart
    }
    var freshStart: TalkFreshStart? { messageCount == 0 ? freshScreen : nil }
    var messageCount: Int { localMessages.count + (launch?.messages.count ?? 0) + (launch?.followUps.count ?? 0) }
    private var launchUsers: [TalkEvent] = []
    private var latestLaunchUserDate: Date?
    var launchLinks: [Int: LaunchTalk.Message] { launch?.links(in: launchUsers) ?? [:] }
    func launchBubbles(excluding links: [Int: LaunchTalk.Message]) -> [LaunchTalk.Message] {
        guard let launch else { return [] }
        let linked = Set(links.values.map(\.id))
        let latestUserDate = loaded && mirrorAt == nil && snapshot?.source == "transcript"
            ? latestLaunchUserDate : nil
        return launch.messages.filter { message in
            guard !linked.contains(message.id) else { return false }
            guard message.delivered, let latestUserDate,
                  let deliveredAt = TalkActivity.date(message.receipt?.updatedAt ?? message.receipt?.createdAt) else { return true }
            return latestUserDate < deliveredAt.addingTimeInterval(-1)
        }
    }
    var freshAwaitingInput: Bool { freshStart?.awaitingInput == true }
    /// A new Claude or Codex seat whose screen is still blank: its start-up hooks
    /// run before the CLI draws anything (about 30 s on 2026-12-10), while mycmux
    /// already calls the live process working. Say it is starting, not thinking.
    var freshBlank: Bool {
        guard messageCount == 0, events.isEmpty, let snapshot, snapshot.source != "transcript",
              ["claude", "codex"].contains(snapshot.agent ?? ""), let lines = snapshot.lines else { return false }
        if let activity = snapshot.activity, activity.isLive, activity.toolCount > 0 || activity.latestStep != nil { return false }
        return lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    private var workHistory = TalkWorkHistory()
    private var activityRevision = 0
    private var paneRevision = 0
    var work: TalkWork? { workHistory.current }
    private(set) var workSummaries: [String: TalkWork] = [:]
    private(set) var unplacedWork: [TalkWork] = []
    // Only a server-recorded launch can make an empty seat look as if it is starting.
    var seatStartedAt: Date? { TalkActivity.date(snapshot?.startedAt) }
    var showsStartupClock: Bool {
        guard events.isEmpty, freshScreen == nil, !freshBlank else { return false }
        return work.map { !$0.isLive } ?? !thinking
    }
    var starting: Bool { TalkWork.isStarting(events: events, startedAt: seatStartedAt) }
    // A legacy server may resend a whole window. The mutating merge
    // knows whether anything changed only after checking the overlap.
    @ObservationIgnored private var history = TalkTimeline.History()
    private var historyRevision = 0
    var events: [TalkEvent] { _ = historyRevision; return history.events }
    var rows: [TalkTimeline.Row] { _ = historyRevision; return history.rows }
    var maximumCursor: Int { _ = historyRevision; return history.maximumCursor ?? 0 }
    /// Counts each time the room gave up the history it showed for one the reader had
    /// not seen: a saved copy that the first read (or a mirror's copy) showed to be
    /// another conversation's. New lines are counted within one generation (E14).
    private(set) var historyGeneration = 0
    // Read by the screen on revision changes. Before pages move the
    // cursor without triggering a new-line observation of their own.
    @ObservationIgnored private(set) var arrivals = TalkArrivals()
    /// Counts each time the rows on screen stopped being the conversation they were
    /// drawn for: a saved or relayed copy that was another conversation, the pane
    /// moving to another conversation, a transcript giving way to a terminal screen,
    /// or the room ending because the PC switched it. A row keeps its place only
    /// within one generation. The read that names the conversation a copy was drawn
    /// for (the copy knew none) is not a change, nor is live data replacing a relayed
    /// copy of the same conversation.
    private(set) var conversationGeneration = 0
    /// Whether the screen shows any history: lines, or a transcript read that is
    /// empty. A stand-in (terminal) screen without lines shows none (E15, E16).
    var showsHistory: Bool { !events.isEmpty || snapshot?.source == "transcript" }
    private(set) var reservations: [TalkReservation] = []
    private(set) var retriedReservations: Set<String> = []
    var listedReservations: [TalkReservation] {
        guard let launch else { return reservations }
        let receipts = launch.messages.compactMap(\.receipt).filter {
            $0.reason != "stoppedOnPhone" && ($0.status != "failed" || $0.createdAt != nil)
        }
        let ids = Set(receipts.map(\.id))
        return reservations.filter { !ids.contains($0.id) } + receipts
    }
    private(set) var question: TalkAskResponse?
    private(set) var pickerSending = false
    private(set) var interrupting = false
    private(set) var selectionRejected = false
    private(set) var pickerReceivedAt: Double?
    private var selectionReadID = 0
    private var preservingSelectionReads = 0
    private var dialogConfirmation = TalkDialogConfirmation()
    private var dialogExpiry: Task<Void, Never>?
    private var clearConfirmation = TalkClearConfirmation()
    private var clearExpiry: Task<Void, Never>?
    let slash: TalkSlashStore
    var picker: TalkPicker? { question?.ask == nil ? question?.picker : nil }
    var dialog: TalkDialog? { question?.ask == nil && picker == nil ? question?.dialog : nil }
    var pendingQuestion: TalkPendingQuestion? { question?.ask == nil && picker == nil ? question?.pending : nil }
    var selectionCardOpen: Bool { picker != nil || dialog != nil || pendingQuestion != nil }
    var dialogEnterArmed: Bool {
        dialog?.fingerprint.map { dialogConfirmation.armed(for: $0) } == true
    }
    var clearArmed: Bool { clearConfirmation.armed(for: TalkSendText.normalize(draft)) }
    var workingForInterrupt: Bool { snapshot?.status == "working" && !freshAwaitingInput && !freshBlank }
    var canInterrupt: Bool {
        ended == nil && loaded && mirrorAt == nil && workingForInterrupt
        && snapshot?.offersInterrupt == true && snapshot?.screenObserved != false
        && snapshot?.agentStatusStale != true && agyWriteAllowed && !questionOpen && !interrupting && !pickerSending
        && !answerRoom.blocksKey && !answerRoom.keyBusy && ownsScreen && terminalNotice == nil
    }
    private(set) var localMessages: [TalkLocalMessage] = []
    private(set) var durations: [Double] = []
    private var recordedDurations: Set<String> = []
    private var historyKey: String { "talk.native.durations:\(base):\(sessionID)" }
    private var cache: TalkCache
    private let cacheDirectory: URL?
    private var cachedRecord: TalkCache.Record?
    private var savedIdentity: TalkConversationIdentity?
    let prompts: TalkPromptStore
    let viewMemory = TalkViewMemory()
    private var savedCursor = -1
    private var lastSaved = Date.distantPast
    var usualSeconds: Double? { TalkProgressHistory.median(durations) }
    private(set) var error: String?
    private(set) var ended: String?
    private(set) var endedTitle: String?
    private(set) var ancillaryErrors: [String: String] = [:]
    private(set) var olderError: String?
    private var localMutationError: String?
    // A stopped tap is not a failed write. Follow that operation's current
    // input hint without saving an in-progress sentence in the transcript.
    private var stoppedForAnswer: String?
    private(set) var mutationError: String? {
        get {
            if let stoppedForAnswer, stoppedForAnswer == answerAttempt?.id, let answerInputHint {
                return answerInputHint
            }
            return localMutationError ?? agyComposer?.notice
        }
        set {
            stoppedForAnswer = nil
            localMutationError = newValue
            selectionResult = nil
        }
    }
    private(set) var selectionResult: String?
    var visibleNotices: (retention: String?, transcriptError: String?) {
        let notice = launch?.retentionNotice
        let error = localMutationError ?? agyComposer?.notice
        if let error, localMessages.contains(where: { !$0.dispatched && $0.reasonLine == error }) { return (notice, nil) }
        // A submit can cross the deadline without a change to the launch record.
        // Keep the header observing the error and suppress only its scrolling copy.
        return (notice, selectionResult == nil && error != notice ? error : nil)
    }
    @ObservationIgnored var announce: @MainActor (String) -> Void = {
        UIAccessibility.post(notification: .announcement, argument: $0)
    }
    private func reportSelectionResult(_ message: String) {
        mutationError = message
        selectionResult = message
        announce(message)
    }
    private(set) var loading = false
    private(set) var loadingOlder = false
    #if DEBUG
    /// A synchronous test observation of the handoff to the scroll owner.
    @ObservationIgnored var olderTaskWillReturn: ((TalkOlderOutcome) -> Void)?
    @ObservationIgnored var openingTrace: ((String) -> Void)?
    #endif
    var sending: Bool { localOutbox.drainTask != nil || agyComposer?.outbox.drainTask != nil }
    private(set) var attaching = false
    private var answerRoom: TalkAnswerRoom
    var asking: Bool { answerRoom.posting != nil }
    private(set) var answerNotice: String? {
        get { answerRoom.notice }
        set { answerRoom.notice = newValue }
    }
    private(set) var answerChecking = false {
        didSet {
            if answerChecking { answerRoom.checker = self }
            else if answerRoom.checker === self { answerRoom.checker = nil }
        }
    }
    private(set) var answerNeedsPC: Bool {
        get { answerRoom.needsPC }
        set { answerRoom.needsPC = newValue }
    }
    var showAnswerPCButton: Bool {
        answerNeedsPC || question?.pcRequired == true || (answerRoom.blocksKey && !answerRoom.checking && !asking && !waitingForReceipt)
    }
    var hideAnswerControls: Bool { answerRoom.checking || waitingForReceipt || showAnswerPCButton || question?.closedExplanation == true }
    // Ordinary ancillary reads must not race the receipt checks or keep them
    // alive in the background. Only the visible status card starts this task.
    @ObservationIgnored private var tracksAnswerScreen = false
    @ObservationIgnored private var deferredSelection = false
    @ObservationIgnored var answerScreenActive = false {
        didSet {
            let first = !tracksAnswerScreen
            tracksAnswerScreen = true
            if answerScreenActive {
                leftRoom = false
                if let old = answerRoom.activeScreen, old !== self {
                    old.answerGeneration += 1
                    old.cancelReceiptCheck()
                }
                answerRoom.activeScreen = self
            } else if answerRoom.activeScreen === self { answerRoom.activeScreen = nil }
            if first || oldValue != answerScreenActive { receiptVisibilityChanged() }
        }
    }
    @ObservationIgnored var answerCardVisible = false {
        didSet { if oldValue != answerCardVisible { receiptVisibilityChanged() } }
    }
    @ObservationIgnored private var receiptTask: Task<Void, Never>?
    @ObservationIgnored private var firstReceiptCheck = false
    private var receiptID: String? {
        guard let attempt = answerAttempt, attempt.outcome == .unconfirmed,
              attempt.checksReceipt == true, attempt.requestID != nil else { return nil }
        return attempt.id
    }
    var waitingForReceipt: Bool { receiptID != nil }
    private func receiptVisibilityChanged() {
        answerGeneration += 1
        if !answerScreenActive || !answerCardVisible || !answerCovers.isEmpty {
            if answerRoom.visible === self { answerRoom.visible = nil }
            if answerChecking && !waitingForReceipt { deferredSelection = true }
            firstReceiptCheck = false
            cancelReceiptCheck()
        } else {
            if let other = answerRoom.visible, other !== self {
                other.answerGeneration += 1
                other.cancelReceiptCheck()
            }
            answerRoom.visible = self
            if waitingForReceipt {
                deferredSelection = false
                startReceiptCheck()
                return
            }
        }
        resumeDeferredSelection()
    }

    // Before a status card exists, the room itself owns ordinary polling.
    // Once there is an answer to check, its card must be on screen as well.
    private var canReadSelection: Bool {
        presentedRoom && (!tracksAnswerScreen || answerNotice == nil || (answerCardVisible && answerRoom.visible === self))
    }
    private func permitsOrdinaryRead(_ ticket: AnswerCheckTicket) -> Bool {
        !Task.isCancelled && canReadSelection && !asking && !pickerSending
            && ticket == answerCheckTicket && answerRoom.current(ticket.operation)
    }
    private func resumeDeferredSelection() {
        guard deferredSelection, canReadSelection, !answerChecking, !waitingForReceipt,
              !asking, !pickerSending, receiptTask == nil else { return }
        deferredSelection = false
        let ticket = answerCheckTicket
        receiptTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { receiptTask = nil } }
            guard permitsOrdinaryRead(ticket) else { return }
            await recheckAnswer()
        }
    }
    private func cancelReceiptCheck() {
        returnTimer?.cancel()
        returnOffered = nil
        answerChecking = false
        guard let receiptTask else { return }
        receiptTask.cancel()
        self.receiptTask = nil
        selectionReadID += 1
    }
    enum AnswerCover { case commands, jump, rename, file, prompts, picker, alert, seatClose, host }
    @ObservationIgnored private var answerCovers: Set<AnswerCover> = []
    private var answerGeneration = 0
    func setAnswerCover(_ cover: AnswerCover, _ presented: Bool) {
        let wasCovered = !answerCovers.isEmpty
        if presented { answerCovers.insert(cover) }
        else { answerCovers.remove(cover) }
        if wasCovered != !answerCovers.isEmpty { receiptVisibilityChanged() }
    }

    struct AnswerCheckTicket: Equatable, Sendable {
        let generation: Int
        let version: Int
        let operation: String?
        let receipt: String?
    }
    var answerCheckTicket: AnswerCheckTicket {
        .init(generation: answerGeneration, version: answerRoom.version,
              operation: answerAttempt?.id, receipt: receiptID)
    }
    private func permitsCheck(_ ticket: AnswerCheckTicket) -> Bool {
        !Task.isCancelled && ownsScreen && answerScreenActive && answerCardVisible && answerCovers.isEmpty
            && !leftRoom && ended == nil && !asking && !pickerSending && answerRoom.visible === self
            && ticket == answerCheckTicket && answerRoom.current(ticket.operation)
    }
    func recheckAnswer(_ ticket: AnswerCheckTicket) async {
        guard permitsCheck(ticket), !answerRoom.checking, !answerRoom.keyBusy else { return }
        // Consume the button's displayed ticket synchronously, including for
        // ordinary checks whose result leaves the same operation on screen.
        answerGeneration += 1
        await recheckAnswer()
    }
    #if DEBUG
    @ObservationIgnored var receiptReader: (@MainActor () async throws -> TalkAskResponse)?
    var receiptFlight: Task<Void, Never>? { receiptTask }
    #endif
    private func readSelection(check: AnswerCheckTicket?, ticket: AnswerCheckTicket, deadline: TalkReadDeadline) async throws -> (value: TalkAskResponse, receivedAt: Double) {
        let timeout = try deadline.timeout()
        if let check {
            guard permitsCheck(check) else { throw CancellationError() }
            #if DEBUG
            if let receiptReader {
                return (try await receiptReader(), ProcessInfo.processInfo.systemUptime)
            }
            #endif
            return try await client.timed("talk/\(sessionID)/ask", as: TalkAskResponse.self, timeout: timeout,
                                          beforeRead: { [weak self] in deadline.live && self?.permitsCheck(check) == true })
        }
        return try await client.timed("talk/\(sessionID)/ask", as: TalkAskResponse.self, timeout: timeout,
                                      beforeRead: { [weak self] in deadline.live && self?.permitsOrdinaryRead(ticket) == true })
    }
    struct ReceiptClock {
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        var sleep: @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        }
    }
    @ObservationIgnored var receiptClock = ReceiptClock()
    let answerSteps: TalkSelectStubFixture.AnswerSteps?
    func waitForReceiptCheck() async { await receiptTask?.value }
    @ObservationIgnored private var returnTimer: Task<Void, Never>?
    private var emptyReceipt: String?
    private var returnOffered: String?
    var canReturnAfterPCCheck: Bool {
        guard let id = receiptID else { return false }
        return !answerChecking && emptyReceipt == id && returnOffered == id
    }
    private func offerReturn(_ id: String, automatic: Bool) {
        guard emptyReceipt == id else { return }
        let remaining = answerAttempt?.receiptDeadline?.timeIntervalSinceNow ?? 0
        if automatic || remaining <= 0 { returnOffered = id; return }
        // Returning early permits one GET. The rest of the budget changes
        // only the button, never the number of network reads.
        returnTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard let self, receiptID == id, emptyReceipt == id else { return }
            returnOffered = id
        }
    }
    // Only a question the phone knows is still open asks for the screen check
    // before an ordinary chat write. The server already holds a chat send
    // (reserved: questionOpen, seatBusy, statusUnreadable) whenever the PC shows
    // a question, a draft or an unreadable input line, and mycmux refuses a
    // guarded write whose attention moved on. Checking every terminal-backed
    // seat here (2026-12-13 c31089b) read the PC screen twice and refused the
    // send whenever it moved, so nearly every send to a working seat (spinner,
    // timer, alternate screen) stayed unsent (owner report 2026-12-14).
    private var needsComposerCheck: Bool {
        if Self.checksComposerBeforeEveryWrite {
            // The rule 202612140815/0950 shipped, kept for tests only.
            if snapshot?.agent == "codex" { return true }
            return snapshot?.agent == "claude" && (answerRoom.checkComposer || pendingQuestion != nil
                || snapshot?.terminalSessionId != nil || snapshot?.source == "terminal")
        }
        return (snapshot?.agent == "claude" || snapshot?.agent == "codex") && pendingQuestion != nil
    }
    /// Tests only. The screen reader behind this check still guards a write
    /// while a question is open, so QuestionFlowTests and the stub UI tests
    /// (`-PocketStubEveryWriteCheck YES`) turn the 0815/0950 rule back on to keep
    /// exercising it. Never on outside the stub.
    static var checksComposerBeforeEveryWrite =
        PocketStub.active && TalkLaunch.argument("-PocketStubEveryWriteCheck") == "YES"

    private var composerIssue: TalkComposerScreen.PromptIssue?
    private func freshComposer(_ ticket: AnswerCheckTicket, proof: TalkSelectionRead, returning: Bool,
                               deadline: TalkReadDeadline = .composer(), requireIdle: Bool = false,
                               approved: TalkComposerScreen.Capture? = nil) async -> TalkAskResponse? {
        let generation = conversationGeneration, room = answerRoom, target = sessionID
        guard let previous = snapshot, previous.agent == "claude" || previous.agent == "codex"
        else { composerIssue = .target; return nil }
        let valid: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled, self.answerRoom === room, self.sessionID == target,
                  self.conversationGeneration == generation, self.answerCheckTicket == ticket,
                  self.snapshot?.conversation == previous.conversation,
                  self.snapshot?.terminalSessionId == previous.terminalSessionId,
                  self.snapshot?.terminalTarget == previous.terminalTarget,
                  self.snapshot?.offersSend == true, room.current(ticket.operation), self.ownsScreen,
                  !self.asking, !self.pickerSending else { return false }
            if returning { return self.permitsCheck(ticket) }
            return !self.questionOpen && self.pendingInputNotice == nil && !room.checking
                && (!requireIdle || self.specReady)
        }
        composerIssue = nil
        do {
            let check = TalkComposerCheck(client: client, sessionID: target, room: room, deadline: deadline, allowed: valid)
            let result = try await check.read(proof, previous: previous, expectedTerminal: previous.terminalSessionId,
                                              requireIdle: requireIdle, emptyHistory: events.isEmpty, approved: approved)
            guard proof.current, deadline.live else { throw TalkComposerScreen.PromptIssue.changed }
            if !result.permitsOrdinaryInput {
                composerIssue = result.available == true ? .record : .unreadable
            }
            return result
        } catch let issue as TalkComposerScreen.PromptIssue { composerIssue = deadline.live ? issue : .expired }
        catch is DecodingError { composerIssue = .unreadable }
        catch { composerIssue = deadline.live ? .connection : .expired }
        return nil
    }

    func returnAfterPCCheck() {
        let ticket = answerCheckTicket
        guard canReturnAfterPCCheck, permitsCheck(ticket), let attempt = answerAttempt else { return }
        returnOffered = nil
        emptyReceipt = nil
        answerChecking = true
        receiptTask = Task { [weak self] in
            guard let self else { return }
            let proof = TalkSelectionRead(answerRoom)
            let latest = await freshComposer(ticket, proof: proof, returning: true)
            guard !Task.isCancelled, ticket.generation == answerGeneration else { return }
            receiptTask = nil
            answerChecking = false
            guard permitsCheck(ticket), latest == nil || proof.current else { return }
            if let latest { applySelection(latest) }
            guard receiptID == attempt.id, answerRoom.current(attempt.id) else { return }
            guard latest?.permitsOrdinaryInput == true else {
                answerNeedsPC = true
                let message = composerIssue == .question ? "入力欄に質問が残っているため、トークに戻れません。"
                    : "トークに戻れません。" + (composerIssue ?? .unreadable).explanation
                answerNotice = message
                announce(message)
                return
            }
            answerRoom.requireComposerCheck()
            answerRoom.preventRepost(attempt)
            guard answerRoom.replace(nil, matching: attempt.id) else { return }
            answerAwaitingSelection = false
            answerNeedsPC = false
            answerNotice = nil
            resumedAnswerID = nil
            discardFreeDraft()
        }
    }
    func checkNotificationAnswer() {
        guard waitingForReceipt, answerRoom.visible === self else { return }
        firstReceiptCheck = true
        startReceiptCheck()
    }
    private func startReceiptCheck() {
        guard !answerChecking, let id = receiptID, permitsCheck(answerCheckTicket) else { return }
        answerGeneration += 1
        let ticket = answerCheckTicket
        returnTimer?.cancel()
        returnOffered = nil
        let automatic = firstReceiptCheck
        firstReceiptCheck = false
        answerChecking = true
        answerNotice = TalkAnswerCopy.checking
        let clock = receiptClock, origin = receiptClock.now()
        receiptTask = Task { [weak self] in
            // Never drain past deadlines after a slow reply or a stalled run loop.
            for second in automatic ? [2, 6, 14, 30] : [0] {
                guard self?.permitsCheck(ticket) == true else { break }
                let deadline = origin + .seconds(second)
                if automatic {
                    if clock.now() >= deadline { continue }
                    do { try await clock.sleep(deadline) } catch { break }
                    // Allow normal timer jitter, but skip a missed tick.
                    if clock.now() >= deadline + .seconds(1) { continue }
                }
                guard self?.permitsCheck(ticket) == true else { break }
                await self?.refreshSelection(check: ticket, timeout: 3)
            }
            guard !Task.isCancelled, let self, answerGeneration == ticket.generation else { return }
            receiptTask = nil
            answerChecking = false
            if receiptID == id {
                answerNotice = TalkAnswerCopy.unconfirmed
                offerReturn(id, automatic: automatic)
            }
            if answerAttempt?.id == id, let answerNotice { announce(answerNotice) }
        }
    }
    private var answerAttempt: TalkAnswerAttempt? { answerRoom.attempt }
    private var answerAwaitingSelection: Bool {
        get { answerRoom.awaiting }
        set { answerRoom.awaiting = newValue }
    }
    private var resumedAnswerID: String?
    private var answerJournal: TalkAnswerJournal { TalkAnswerJournal(base: base, sessionID: sessionID) }
    var answerBlocked: Bool { answerAwaitingSelection }
    /// Keep unfinished replies in memory when the reader leaves and returns. Never carry
    /// keyboard focus to a reopened room or to a question that just disappeared.
    private struct FreeDraft {
        let id = UUID()
        let conversation: TalkConversationIdentity?
        let agyFingerprint: String?
        let requestID: String?
        var entry: TalkAskFreeEntry
    }
    private static var freeDrafts: [String: FreeDraft] = [:]
    @ObservationIgnored private var freeDraft: FreeDraft?
    private var freeDraftKey: String { (dryRun ? "dry:" : "") + answerJournal.key }
    /// The question a "try again" refusal (too long, vim, bad character) was about: while the
    /// same question stays open the message stays, even if a reread gives it a new fingerprint.
    private var refusalKey: String?
    func askFreeEntry(for ask: TalkAsk) -> TalkAskFreeEntry? {
        guard let draft = freeDraft, draft.conversation == snapshot?.conversation,
              snapshot == nil || question?.ask != nil, draft.entry.key == TalkAnswerCopy.questionKey(ask) else { return nil }
        return draft.entry
    }
    func keepAskFreeEntry(_ entry: TalkAskFreeEntry?) {
        guard !leftRoom, answerAttempt?.sentWithoutReceipt != true,
              answerAttempt?.outcome != .delivered, answerAttempt?.outcome != .advanced else { return }
        guard let entry else { discardFreeDraft(); return }
        let identity = snapshot?.conversation
        var draft = FreeDraft(conversation: identity,
                              agyFingerprint: snapshot?.agyIdentity == nil ? nil : question?.fingerprint,
                              requestID: question?.answerRequestID, entry: entry)
        freeDraft = draft
        guard let identity, !sessionID.isEmpty, identity.agent == "claude" || identity.sessionID != nil else { return }
        draft.entry.focused = false
        Self.freeDrafts[freeDraftKey] = draft
    }
    private func discardFreeDraft() {
        if !leftRoom || Self.freeDrafts[freeDraftKey]?.id == freeDraft?.id {
            Self.freeDrafts[freeDraftKey] = nil
        }
        freeDraft = nil
    }
    private func reconcileFreeDraft(_ value: TalkAskResponse) {
        guard !leftRoom, let identity = snapshot?.conversation,
              var draft = freeDraft ?? Self.freeDrafts[freeDraftKey] else { return }
        guard let saved = draft.conversation, saved.match(identity) != .different else {
            discardFreeDraft()
            return
        }
        if let savedID = draft.requestID, let currentID = value.answerRequestID, savedID != currentID {
            discardFreeDraft()
            return
        }
        guard let ask = value.ask else {
            if value.available == true && value.pending == nil && value.picker == nil && value.dialog == nil {
                discardFreeDraft()
            } else { freeDraft?.entry.focused = false }
            return
        }
        guard saved == identity else { freeDraft?.entry.focused = false; return }
        guard draft.entry.key == TalkAnswerCopy.questionKey(ask),
              draft.agyFingerprint == nil || draft.agyFingerprint == value.fingerprint else {
            discardFreeDraft()
            return
        }
        if value.freeTextAllowed != true { draft.entry.focused = false }
        freeDraft = draft
    }
    var canAnswer: Bool {
        guard let question, question.permitsCardAnswer else { return false }
        return agyWriteAllowed && !asking && !answerRoom.checking && !answerRoom.keyBusy && !answerBlocked && !vimBlocked
            && !answerNeedsPC && answerRoom.refusal(for: question) == nil && answerAttempt?.outcome != .delivered
            && !answerRoom.protects(question.answerRequestID, fingerprint: question.fingerprint)
    }
    /// After a `vim` refusal the PC cursor is on the typing row and the phone cannot answer
    /// that question, by typing or by choosing: the card stays shut while the same question is open.
    private var vimKey: String?
    var vimBlocked: Bool {
        guard let key = vimKey, let ask = question?.ask else { return false }
        return TalkAnswerCopy.questionKey(ask) == key
    }
    private var askEpoch = 0
    private(set) var canceling: Set<String> = []
    // The relay cannot serve older pages. Hide the live head while offline,
    // keeping it for a verified, overlapping return to the same transcript.
    private var liveHead: TalkHistoryHead?
    var nextBefore: String? { mirrorAt == nil ? liveHead?.before : nil }
    var atStart: Bool { mirrorAt != nil || liveHead?.atStart == true }
    private(set) var loaded = false
    private(set) var revision = 0
    private(set) var olderRevision = 0
    private var localDraftRevision = 0
    var draftRevision: Int { localDraftRevision + (agyComposer?.draftRevision ?? 0) }
    private(set) var questionRevision = 0
    private(set) var deliveryRevision = 0
    private(set) var replyRevision = 0
    private(set) var failureRevision = 0
    private(set) var waitUpdates = 0
    private(set) var running = false
    // Runs waiting for the previous one to finish unwinding (runWhileActive).
    @ObservationIgnored private var runEndWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var nextRunWaiter = 0
    private func wakeRunWaiter(_ id: Int) { runEndWaiters.removeValue(forKey: id)?.resume() }
    // The reader's intent to follow the newest line. The scroll coordinator is
    // its sole writer; touch and momentum suspend movement even before a drag
    // crosses the 24-point reading threshold. pin= reports this intent.
    var followingNewest = true
    // How many lines the room had on screen before the server answered.
    private(set) var seededFromCache = 0
    // When those lines were saved. Until the room's own snapshot lands the
    // history is labelled with this time.
    private(set) var cachedAt: Date?
    static let clockTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    /// The line above the saved history while the room waits for its first
    /// snapshot, or nil once the snapshot is there (or nothing was saved).
    var cachedNotice: String? {
        if let mirrorAt, !events.isEmpty {
            return "\(Self.clockTime.string(from: mirrorAt)) 時点の履歴 · Mac mini の写し"
        }
        guard !loaded, seededFromCache > 0 else { return nil }
        let time = Self.clockTime.string(from: cachedAt ?? bornAt)
        if ConnectionMonitor.shared.state == .tailnetWaking {
            return "\(time) 時点の履歴 · " + ConnectionCopy.tailnetWaking
        }
        return error == nil ? "\(time) 時点の履歴 · 更新中" : "\(time) 時点の履歴 · Win につながりません"
    }
    // What the room itself saw, in milliseconds from the moment it was built:
    // when the first lines were on screen, and when the server's own answer
    // landed. Measuring this from outside catches the harness waiting for a
    // quiet app, which this app never is while it long polls.
    let bornAt = Date()
    // From the tap on the list to this room existing. The room's own clock
    // starts here, so without this the navigation and the building of the screen
    // are invisible — and that is the part a person waits through.
    let openMs: Int?
    // The instant the room is measured from: the tap on the list when there was
    // one, otherwise the moment the room was built (a link or a notification).
    let openedAt: PocketMetrics.Instant
    let openedFromTap: Bool
    let attempt = String(UUID().uuidString.prefix(8))
    private var openingEnded = false
    private var openingAbandoned = false
    private var openingWaitTask: Task<Void, Never>?
    private var hedgePaint = false
    private var firstAnswerFailed = false
    private var openingInflight = 0
    private var openingReads = 0

    private var openingExtra: [String: PocketMetrics.Value] {
        PocketMetrics.connectionExtra().merging([
            "attempt": .text(attempt), "cached": .flag(seededFromCache > 0),
            "tap": .flag(openedFromTap), "reads": .number(Double(openingReads))
        ]) { _, value in value }
    }
    private func watchOpening() {
        guard openingWaitTask == nil, !openingEnded else { return }
        // Start when the store actually serves a screen. SwiftUI can retain
        // discarded State initializers; those must not emit phantom attempts.
        // The origin stays the tap/init time, including time before activation.
        // Do not retain an unused SwiftUI store across sleeps.
        openingWaitTask = Task { [weak self] in
            for stage in [3, 10] {
                guard let start = self?.openedAt, let scale = self?.timeScale else { return }
                do {
                    try await Task.sleep(for: .seconds(max(0, Double(stage) * scale - PocketMetrics.ms(since: start) / 1000)))
                } catch { return }
                guard let self, !self.openingEnded else { return }
                var extra = self.openingExtra
                extra["stage"] = .number(Double(stage))
                extra["inflight"] = .flag(self.openingInflight > 0)
                PocketMetrics.record("talk_wait", ms: PocketMetrics.ms(since: start), session: self.sessionID, extra: extra)
                PocketMetrics.openOverlay.attempt = self.attempt
                PocketMetrics.openOverlay.revision += 1
            }
        }
    }
    private func failOpening(_ failure: [String: PocketMetrics.Value]) {
        guard !openingEnded else { return }
        openingEnded = true
        openingAbandoned = failure["reason"] == .text("abandoned")
        openingWaitTask?.cancel()
        PocketMetrics.record("talk_fail", ms: PocketMetrics.ms(since: openedAt), session: sessionID,
                             extra: openingExtra.merging(failure) { _, value in value })
        #if DEBUG
        openingTrace?("failed")
        #endif
        PocketMetrics.openOverlay.attempt = attempt
        PocketMetrics.openOverlay.revision += 1
    }
    func roomLeft() {
        answerScreenActive = false
        selectionReadID += 1
        answerGeneration += 1
        freeDraft?.entry.focused = false
        if sessionID.isEmpty, launch != nil {
            if !leftRoom { PocketMetrics.record("launch_talk_left", ms: PocketMetrics.ms(since: openedAt)) }
            leftRoom = true
            return
        }
        leftRoom = true
        if agyComposer?.room === self { agyComposer?.room = nil }
        failOpening(["reason": .text("abandoned"), "phase": .text("request")])
    }
    private func snapshotFailed(_ error: Error, first: Bool) {
        let failure = PocketMetrics.failure(error)
        if !openingEnded { failOpening(failure) }
        else if rowsPainted, seededFromCache > 0, first, !firstAnswerFailed {
            firstAnswerFailed = true
            var extra = PocketMetrics.connectionExtra().merging(failure) { _, value in value }
            extra["attempt"] = .text(attempt)
            PocketMetrics.record("talk_answer_fail", ms: PocketMetrics.ms(since: openedAt), session: sessionID, extra: extra)
        }
    }
    // Set when the first transcript row actually appears on screen, not when
    // the cache was read (the 2026-09-16 mistake this replaces).
    private(set) var paintedAt: Int?
    private(set) var answeredAt: Int?
    // What the server's answer did to what was already on screen. A room that
    // paints in 11ms still reads as unsettled if the lines it painted are then
    // replaced under the reader.
    private(set) var settleKept = 0
    private(set) var settleAdded = 0
    private(set) var settleDropped = 0
    // How stale the newest line is when it lands: the gap between the time the
    // seat wrote it and the moment it is on screen. This is the half of 送受信
    // that was never measured.
    private(set) var receiveMs: [Int] = []
    // The gap a person actually feels on send: from the tap to their own words
    // being on screen. The composer hands over the moment of the tap.
    private(set) var echoMs: Int?
    func submitted(at tap: PocketMetrics.Instant = PocketMetrics.now) { pendingTap = tap }
    private var pendingTap: PocketMetrics.Instant?
    // Each bubble's own tap, so its bubble/response/unlock are measured from it.
    private var sendTaps: [String: PocketMetrics.Instant] = [:]
    private var bubblesSeen: Set<String> = []
    private func markEcho(_ id: String) {
        guard let tap = pendingTap else { return }
        pendingTap = nil
        sendTaps[id] = tap
        echoMs = Int(PocketMetrics.ms(since: tap))
    }
    /// The person's own bubble is on screen.
    func bubbleAppeared(_ id: String) {
        guard let tap = sendTaps[id], bubblesSeen.insert(id).inserted else { return }
        PocketMetrics.record("send_bubble", ms: PocketMetrics.ms(since: tap), session: sessionID)
    }
    private var rowsPainted = false
    /// A transcript row is on screen. Keep its timestamp even after an opening
    /// has ended; a first row after abandonment is a diagnostic, not a new terminal.
    func rowAppeared() {
        guard !rowsPainted else { return }
        rowsPainted = true
        paintedAt = Int(Date().timeIntervalSince(bornAt) * 1000)
        paintOpening()
    }
    private func paintOpening(empty: Bool = false) {
        guard !openingEnded || (!empty && (openingAbandoned || hedgePaint)) else { return }
        let late = openingAbandoned
        if !openingEnded {
            openingEnded = true
            openingWaitTask?.cancel()
        }
        var extra: [String: PocketMetrics.Value] = [
            "cached": .flag(seededFromCache > 0), "beforeAnswer": .flag(snapshot == nil),
            "tap": .flag(openedFromTap), "attempt": .text(attempt)
        ]
        if empty { extra["empty"] = .flag(true) }
        if hedgePaint { extra["hedge"] = .flag(true) }
        if late { extra["late"] = .flag(true) }
        PocketMetrics.openOverlay.attempt = attempt
        PocketMetrics.record("talk_paint", ms: PocketMetrics.ms(since: openedAt), session: sessionID, extra: extra)
    }
    private func mark(_ value: inout Int?) {
        guard value == nil else { return }
        value = Int(Date().timeIntervalSince(bornAt) * 1000)
    }
    let videos = VideoAttachments()
    private var localDraft = ""
    private var draftEdits: Int { failedDrafts.editorRevision + (agyComposer?.draftRevision ?? 0) }
    private var restoredDraftID: String?
    private(set) var failedDrafts = TalkFailedDrafts()
    var draft: String { agyComposer?.draft ?? localDraft }
    var sharesAgyDraft: Bool { agyComposer != nil }
    private var draftKey: String { "talk.native.draft:\(base):\(sessionID)" }
    private var agyComposerKey: String { dryRun ? "dry:" + draftKey : draftKey }
    private var agyComposer: AgyComposer?
    private var leftRoom = false

    private func followAgyComposer(for response: TalkResponse) {
        if agyComposer == nil {
            agyComposer = AgyComposer.active.object(forKey: agyComposerKey as NSString)
            if agyComposer == nil, response.agent == "agy" {
                let saved = dryRun ? localDraft : UserDefaults.standard.string(forKey: draftKey) ?? localDraft
                let composer = AgyComposer(key: dryRun ? nil : draftKey, draft: saved)
                AgyComposer.active.setObject(composer, forKey: agyComposerKey as NSString)
                agyComposer = composer
            }
            if agyComposer != nil { localDraftRevision += 1 }
        }
        guard !leftRoom, let composer = agyComposer else { return }
        composer.room = self
        restoreQueuedDrafts(from: composer.outbox, keeping: response.agyIdentity)
    }
    var dryRun: Bool { mutations.dryRun }
    /// A picture that has been uploaded for the draft: the path the seat will
    /// read, and a small copy for the strip above the input. Until this, the
    /// only sign of an attachment was the path in the text.
    struct Attachment: Identifiable, Equatable, Sendable {
        let id: String
        let path: String
        let thumbnail: Data?
        /// The JPEG that was uploaded, shown large when the thumbnail is tapped.
        var image: Data? = nil
    }
    private(set) var attachments: [Attachment] = []
    private(set) var attachmentRevision = 0
    /// The path lines of the pictures and videos on the strip. The input hides
    /// them; the saved and sent draft keeps them, which is how the seat reads
    /// the picture (owner 2026-12-14: the path in the input was in the way).
    var attachedPaths: [String] {
        presentAttachments.map(\.path) + videos.records.map(\.path).filter { TalkAttachmentLines.contains($0, in: draft) }
    }
    /// The rows whose line the draft still holds. An Antigravity draft is shared
    /// with the seat's other rooms and can lose a line without this room saving
    /// it; a row whose line went must not put the picture back into a send.
    var presentAttachments: [Attachment] { attachments.filter { TalkAttachmentLines.contains($0.path, in: draft) } }
    /// The draft as the input shows it.
    func shownDraft(_ value: String) -> String { TalkAttachmentLines.hiding(attachedPaths, in: value) }
    /// What the input holds, as the draft that is saved and sent.
    func fullDraft(typed: String) -> String { TalkAttachmentLines.showing(attachedPaths, after: typed) }
    /// A picture's upload path that came back with a draft -- the room opened
    /// again, a failed send put back -- gets its row again (without the small
    /// copy, which the row reads from the server), so the input still hides it.
    private func adoptUploadLines(_ value: String) {
        let known = Set(attachments.map(\.path) + videos.records.map(\.path))
        // Exactly a line of its own, and not a command: "/model C:\...\uploads\..."
        // fits the transcript's pattern but is "/model" and a path, not a picture.
        let found = TalkImageContent.split(value).paths
            .filter { !known.contains($0) && !Self.isCommandLine($0) && TalkAttachmentLines.contains($0, in: value) }
        guard !found.isEmpty else { return }
        attachments += found.map { Attachment(id: UUID().uuidString, path: $0, thumbnail: nil) }
        attachmentRevision += 1
    }
    /// Rows for picture lines the draft holds but this room has none for -- an
    /// Antigravity draft shared with another room of the seat gets them back
    /// without this room saving it.
    func adoptRestoredPictures() { adoptUploadLines(draft) }
    /// A second path begins after a space ("/model C:\...", "/usr/bin/open /Users/..."):
    /// a command with a path for its argument. A space inside one path
    /// ("C:\Users\First Last\...") is followed by a name, not by a root.
    nonisolated static func isCommandLine(_ line: String) -> Bool {
        line.range(of: #"\s(?:[A-Za-z]:[\\/]|/)"#, options: .regularExpression) != nil
    }
    /// Takes the picture off the draft: the strip and the path line both go.
    func removeAttachment(_ id: String) {
        guard let record = attachments.first(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        attachmentRevision += 1
        // Every line of this path but those the other rows of the same path hold:
        // a second copy left behind would be taken for a picture and come back.
        let others = attachments.filter { $0.path == record.path }.count
        var value = TalkAttachmentLines.removing(record.path, from: draft)
        while TalkAttachmentLines.count(record.path, in: value) > others {
            value = TalkAttachmentLines.removing(record.path, from: value)
        }
        saveDraft(value)
        localDraftRevision += 1
    }
    init(sessionID: String, base: String, client: TalkReadClient? = nil,
         mutations: TalkMutationClient? = nil, testingReads: Bool = false, cacheDirectory: URL?? = nil,
         mirrorBase: String? = nil, mirrorState: (@MainActor () -> ConnectionState)? = nil,
         launch: LaunchTalk? = nil, openingTap: PocketMetrics.Instant? = TalkOpen.take()) {
        let openedFromLaunch = sessionID.isEmpty && launch != nil
        let sessionID = openedFromLaunch ? (launch?.sessionID ?? "") : sessionID
        self.sessionID = sessionID; self.base = base
        self.launchRoom = launch
        self.openedFromLaunch = openedFromLaunch
        self.client = client ?? TalkReadClient(base: base)
        let mutationClient = mutations ?? TalkMutationClient(base: base, sessionID: sessionID,
            dryOutcome: TalkLaunch.dryOutcome)
        self.mutations = mutationClient
        if mutationClient.dryRun, TalkSelectStubFixture.active, TalkLaunch.argument("-PocketStubReceiptSteps") == "YES" {
            let steps = TalkSelectStubFixture.AnswerSteps()
            answerSteps = steps
        } else { answerSteps = nil }
        answerRoom = .open(base: base, sessionID: sessionID, dry: mutationClient.dryRun)
        self.slash = TalkSlashStore(base: base, defaults: mutationClient.dryRun ? TalkPromptStore.dryDefaults : .standard)
        self.testingReads = testingReads
        self.mirrorBase = mirrorBase ?? HarnessEndpoint.base()
        self.mirrorState = mirrorState ?? TalkScrollStubFixture.mirrorState ?? { PocketStore.isTesting && !PocketStub.active ? .winOK : ConnectionMonitor.shared.state }
        let tap = openingTap
        openedAt = tap ?? PocketMetrics.now
        openedFromTap = tap != nil
        openMs = tap.map { Int(PocketMetrics.ms(since: $0)) }
        if let tap {
            PocketMetrics.record("talk_open", ms: PocketMetrics.ms(since: tap), session: sessionID,
                                 extra: ["attempt": .text(attempt)])
        }
        self.prompts = TalkPromptStore(base: base,
            defaults: mutationClient.dryRun ? TalkPromptStore.dryDefaults : .standard)
        // `dryRun` reads `mutations` through self, which is not ready yet here.
        let dry = mutationClient.dryRun
        let directory = dry ? nil : (cacheDirectory ?? TalkCache.defaultDirectory)
        self.cacheDirectory = directory
        self.cache = TalkCache(base: base, sessionID: sessionID, directory: directory)
        if let answerSteps { receiptClock = answerSteps.clock }
        if !sessionID.isEmpty { loadSavedSession() }
        else if openedFromLaunch, let launch { localDraft = launch.draft; adoptUploadLines(localDraft) }
    }

    private func loadSavedSession(keepDraft: Bool = false) {
        agyComposer = AgyComposer.active.object(forKey: agyComposerKey as NSString)
        guard !dryRun else { return }
        failedDrafts = TalkFailedDrafts.open(base: base, sessionID: sessionID)
        if !keepDraft {
            localDraft = failedDrafts.checkingDraft ? "" : UserDefaults.standard.string(forKey: draftKey) ?? ""
            adoptUploadLines(localDraft)
        }
        durations = (UserDefaults.standard.array(forKey: historyKey) as? [Double] ?? []).filter { $0.isFinite && $0 > 0 }.suffix(20).map { $0 }
        // An Antigravity terminal can attach to another conversation.
        // Keep its cached transcript hidden until the server confirms the UUID.
        cachedRecord = TalkLaunch.measureWithoutCache ? nil : cache.loadRecord()
        let cached = cachedRecord?.agent == "agy" ? [] : (cachedRecord?.events ?? [])
        if !cached.isEmpty {
            history = TalkTimeline.History(cached); seededFromCache = events.count
            arrivals.record(history, from: .existing, conversation: conversationGeneration)
            historyChanged(.revised, previousCount: 0)
            cachedAt = cache.savedAt()
        }
        TalkCacheKeeper.pruneOncePerLaunch(cache)
    }

    func bindLaunchSession() {
        guard let launch, launch.base == base, let id = launch.sessionID else { return }
        var provisionalDraft = launch.draft
        if sessionID.isEmpty {
            if !localDraft.isEmpty { provisionalDraft = localDraft }
            sessionID = id
            answerRoom = .open(base: base, sessionID: id, dry: dryRun)
            if answerScreenActive { answerRoom.activeScreen = self }
            mutations = TalkMutationClient(base: base, sessionID: id, session: mutations.session,
                arguments: mutations.dryRun ? ["-PocketDryRunWrites", "YES"] : [], dryOutcome: mutations.dryOutcome)
            cache = TalkCache(base: base, sessionID: id, directory: cacheDirectory)
            loadSavedSession()
            localDraftRevision += 1
        }
        guard sessionID == id, !provisionalDraft.isEmpty else { return }
        // A crash between the two saves may leave both copies. Import that exact suffix only once.
        if draft.isEmpty { saveDraft(provisionalDraft) }
        else if draft != provisionalDraft && !draft.hasSuffix("\n" + provisionalDraft) {
            saveDraft(draft + "\n" + provisionalDraft)
        }
        launch.saveDraft("")
        localDraftRevision += 1
    }

    private var boundLaunch: LaunchTalk? {
        guard let launch, launch.base == base, launch.sessionID == sessionID else { return nil }
        return launch
    }

    func refreshAfterLaunchFollowUp() {
        if running { scheduleRefresh() }
    }

    var title: String { Situation.displayTitle(renamedTitle ?? endedTitle ?? snapshot?.title ?? launch?.title ?? "トーク") }
    private var displayedAgent: String? { snapshot?.appKind ?? snapshot?.agent ?? launch?.record.request.target }
    var agent: String { Copy.agentName(displayedAgent ?? "") }
    var agentMark: String { AppIdentity.mark(displayedAgent) }
    var status: String {
        if freshAwaitingInput { return "待機中" }
        if freshBlank { return "起動中" }
        if snapshot?.agentStatusStale == true || snapshot?.screenObserved == false { return "未観測" }
        return Copy.tabState(snapshot?.status ?? "", canonical: snapshot?.uiState)
    }
    var modelLine: String {
        [agent, status,
         snapshot?.sessionStatus?.line(mark: agentMark) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var thinking: Bool {
        if freshAwaitingInput || freshBlank { return false }
        return TalkActivity.thinking(
            pane: TalkPane(status: snapshot?.status, screenObserved: snapshot?.screenObserved,
                           agentStatusStale: snapshot?.agentStatusStale),
            activity: snapshot?.activity)
    }
    var answerInputHint: String? {
        if asking { return "回答を送っています" }
        if waitingForReceipt { return answerChecking ? "回答を確認中です" : "回答は未確認です" }
        if showAnswerPCButton { return "PC の画面を確認してください" }
        return nil
    }
    var selectionNotice: String { answerInputHint ?? TalkSelectCopy.selectionFirst }
    // A question on the seat's screen owns its keyboard, exactly as on the PC:
    // anything typed there is read as an answer, so the send fails and the
    // message is lost. Measured on 2026-09-15 against a test seat: the server
    // answered `bridgeUnavailable` and the phone only said it could not confirm.
    var questionOpen: Bool {
        question?.ask != nil || question?.picker != nil || question?.dialog != nil
        || question?.hasDeliveryHold == true || (snapshot?.agent == "agy" && pendingQuestion != nil) || selectionRejected || answerBlocked || answerNeedsPC || asking || answerChecking
    }
    // A send in flight does not lock the composer: the next message queues
    // behind it and goes out in order (2026-09-16, 送信のたびに待たされる).
    var queuesLaunchMessage: Bool {
        openedFromLaunch && sessionID.isEmpty && launch != nil && launch?.sessionID == nil
    }
    private var canEditComposer: Bool {
        ended == nil && agyWriteAllowed && !attaching && !videos.busy && !questionOpen
    }
    private var canWriteComposer: Bool { canEditComposer && loaded && mirrorAt == nil }
    var canCompose: Bool {
        // A model or effort switch in flight closes the composer (review T05).
        if switchingSpec { return false }
        if queuesLaunchMessage { return canEditComposer && launch?.acceptsLaunchMessage == true }
        return canWriteComposer && snapshot?.offersSend == true
    }
    // Transcript-only questions do not take ownership of the editor.
    var pendingInputNotice: String? {
        guard !questionOpen, answerRoom.recordedQuestion || (pendingQuestion != nil && question?.closedExplanation != true)
        else { return nil }
        return "PC に質問が残っています。回答してから送信してください。"
    }
    var allowsLaunchWrite: Bool {
        ownsScreen && canSubmit && !switchingSpec && !selectionRejected && !interrupting && !pickerSending
    }
    var canSubmit: Bool { canCompose && pendingInputNotice == nil && !answerRoom.checking && terminalNotice == nil }
    var offersSpecSwitch: Bool {
        agentMark == "CC" && !sessionID.isEmpty && ended == nil && question?.available != false
    }
    private var switchingSpec = false
    private(set) var specNotice: String?
    private var priorSendNotice: String? {
        guard hasPriorSend else { return nil }
        return localMessages.contains(where: { $0.ambiguous })
            ? "前の送信が届いたか確かめられないため、切り替えられません。"
            : "前の送信が終わるまで切り替えられません。"
    }
    var specMenuHint: String {
        if switchingSpec { return "切り替え中です" }
        if let priorSendNotice { return priorSendNotice }
        if canSwitchSpec { return "この席だけ変わります" }
        return thinking ? "作業が終わると切り替えられます" : "いまは切り替えられません"
    }
    private var hasPriorSend: Bool {
        sending || localMessages.contains { $0.waiting || $0.ambiguous }
            || listedReservations.contains { $0.status == "pending" || $0.status == "delivering" }
            || boundLaunch?.waitsToSendInOrder == true || boundLaunch?.preparingDiscard == true
    }
    private var specReady: Bool {
        offersSpecSwitch && canWriteComposer && snapshot?.offersSend == true && ownsScreen && !needsFullSnapshot
            && pendingInputNotice == nil && !answerRoom.checking && !answerRoom.keyBusy
            && !hasPriorSend && !selectionCardOpen && !pickerSending && !interrupting && !freshBlank
            && snapshot?.agentStatusStale != true && snapshot?.screenObserved != false
            && (snapshot?.status == "idle" || freshAwaitingInput)
    }
    var canSwitchSpec: Bool { !switchingSpec && specReady }

    /// Check after authentication, including a renewed token. A header choice never waits
    /// in the outbox, and a change of seat or failed read abandons this choice.
    private func verifySpecSeat(_ identity: TalkConversationIdentity, ticket: AnswerCheckTicket, deadline: TalkReadDeadline) async -> Bool {
        let valid: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.specReady && self.snapshot?.conversation == identity && self.answerCheckTicket == ticket && self.ownsScreen
        }
        guard valid() else { return false }
        do {
            let proof = TalkSelectionRead(answerRoom)
            let queue = try await client.checked("reservations", query: [.init(name: "session", value: sessionID)],
                                                 as: TalkReservations.self, deadline: deadline, valid: valid)
            guard valid(), !queue.reservations.contains(where: { $0.status == "pending" || $0.status == "delivering" }),
                  let selection = await freshComposer(ticket, proof: proof, returning: false, deadline: deadline, requireIdle: true),
                  proof.current else { return false }
            guard selection.permitsOrdinaryInput else { applySelection(selection); return false }
            return deadline.live && valid()
        } catch { return false }
    }

    // The PC may reserve in the gap after verification. Retry only the withdrawal.
    private func withdrawSpecReservation(_ id: String?) async -> Bool {
        guard let id else { return false }
        for _ in 0..<2 {
            if let reply = try? await mutations.perform(.cancel(id)), reply.result == "canceled" { return true }
        }
        return false
    }

    func switchSpec(_ command: String, target: KeyboardTarget? = nil) async {
        let stopped = "席の状態を確かめられなかったため、切り替えていません。"
        let uncertain = "切り替えを確認できません。PC の席を確認してください。"
        func notice(_ message: String) {
            specNotice = message
            announce(message)
        }
        guard !switchingSpec else { return }
        guard canSwitchSpec, target == nil || target == keyboardTarget,
              let identity = snapshot?.conversation else { notice(priorSendNotice ?? stopped); return }
        let ticket = answerCheckTicket, deadline = TalkReadDeadline.write(), displayed = keyboardTarget
        switchingSpec = true; specNotice = nil; composerIssue = nil
        defer { switchingSpec = false }
        let watermark = history.maximumCursor ?? -1 // A first reply at cursor zero is newer (review T29).
        do {
            let response = try await mutations.perform(.send(command), specSwitch: true, deadline: deadline) { [weak self] in
                guard let self, self.keyboardTarget == displayed else { return false }
                let checked = await self.verifySpecSeat(identity, ticket: ticket, deadline: deadline.pass)
                return checked && self.keyboardTarget == displayed
            }
            if response.result == "reserved", response.reason != "confirming" {
                // A write awaiting confirmation cannot be recalled.
                let canceled = await withdrawSpecReservation(response.id)
                notice(canceled ? stopped : "PC に切り替えの予約が残っているかもしれません。一覧の「やめる」で止めてください。")
            } else if response.result == "delivered", response.seat == "working" {
                notice("作業中のため、作業が終わってから切り替わります。")
            } else if response.result == "delivered" {
                var message = TalkLocalMessage(text: command, watermark: watermark, dryRun: dryRun)
                message.status = "delivered"; message.advance(2)
                localMessages.append(message)
                reconcileMessages()
                revision += 1; deliveryRevision += 1
            } else { notice(uncertain) }
        } catch TalkMutationClient.WritePaused.beforeRequest {
            if let issue = composerIssue, issue != .target && issue != .changed {
                notice("切り替えていません。" + issue.explanation)
            } else { notice(stopped) }
        } catch {
            notice(TalkFailure.ambiguous(error) ? uncertain : "切り替えられませんでした。")
        }
        scheduleRefresh()
    }
    var canAttach: Bool {
        canWriteComposer && snapshot?.offersUpload == true && (snapshot?.canUpload == true || snapshot?.offersSend == true)
    }
    /// The room has nothing to show, nothing on the way and nothing to report.
    /// Whatever put it there -- a polling loop that never started, a cache that
    /// was never written -- the screen must not stay blank about it.
    var idle: Bool { launch == nil && ended == nil && rows.isEmpty && snapshot == nil && !loading && error == nil }
    private var notedIdle = false
    /// Tell the server the room came up with nothing, once per room. A blank
    /// room leaves no other trace: the phone asks for nothing, so the access
    /// log shows nothing, and there is no way to tell it from a room nobody
    /// opened (2026-09-19).
    func noteIdle() {
        watchOpening()
        guard !notedIdle, !dryRun else { return }
        notedIdle = true
        PocketMetrics.record("talk_idle", ms: PocketMetrics.ms(since: openedAt), session: sessionID,
                             extra: ["loaded": .flag(loaded), "running": .flag(running),
                                     "reads": .number(Double(snapshotReads)), "attempt": .text(attempt)])
    }
    func saveDraft(_ value: String) {
        let changed = value != draft
        if changed {
            clearConfirmation.reset(); clearExpiry?.cancel()
            restoredDraftID = nil
            pendingReview = nil
            if agyComposer == nil { failedDrafts.edited() }
        }
        if let agyComposer {
            agyComposer.save(value)
        } else {
            localDraft = value
            if sessionID.isEmpty {
                launch?.saveDraft(value)
            } else {
                if !dryRun && changed { failedDrafts.saveEditor(value, draftKey: draftKey) }
            }
        }
        // A path line deleted by hand, or a draft that was sent or cleared,
        // takes its thumbnail with it: the strip only ever shows what the text holds.
        videos.retain(in: value)
        let kept = attachments.filter { TalkAttachmentLines.contains($0.path, in: value) }
        if kept.count != attachments.count { attachments = kept; attachmentRevision += 1 }
        adoptUploadLines(value)
    }
    func runWhileActive() async {
        guard (!PocketStore.isTesting || testingReads), !sessionID.isEmpty, ended == nil else { return }
        // Back in the foreground before the previous run has finished unwinding its
        // cancelled reads: wait for it instead of giving up, which left the room with
        // no reads at all until the next change of scene (B22).
        while running {
            // A return cancelled while it waits goes at once; the run it waited for
            // goes on (E21). Whichever comes first resumes it, and only once.
            guard !Task.isCancelled else { return }
            let id = nextRunWaiter; nextRunWaiter += 1
            await withTaskCancellationHandler {
                await withCheckedContinuation { runEndWaiters[id] = $0 }
            } onCancel: {
                Task { @MainActor in self.wakeRunWaiter(id) }
            }
            guard !Task.isCancelled, ended == nil else { return }
        }
        running = true
        leftRoom = false
        agyComposer?.room = self
        watchOpening()
        PocketMetrics.openOverlay.attempt = attempt
        TalkCacheKeeper.roomOpened(sessionID)
        let mirrorTask = Task { await mirrorLoop() }
        let hedgeTask = Task { await hedgeOpening() }
        defer {
            mirrorTask.cancel()
            hedgeTask.cancel()
            // A previous poll may unwind after the scene has already returned.
            // Visibility belongs to the view, never to the polling task.
            if !answerScreenActive { roomLeft() }
            running = false; persist(force: true); TalkCacheKeeper.roomClosed(sessionID)
            logger.info("polling_stopped session=\(self.sessionID, privacy: .public)")
            let waiting = runEndWaiters.values; runEndWaiters = [:]
            for waiter in waiting { waiter.resume() }
        }
        await refresh()
        guard !Task.isCancelled, ended == nil else { return }
        logger.info("polling_started session=\(self.sessionID, privacy: .public)")
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.waitLoop() }
            group.addTask { await self.auxiliaryLoop() }
            group.addTask { await self.slash.refresh(session: self.client.session) }
            await group.waitForAll()
        }
    }
    /// Tests shrink every wait by this factor; the app runs at 1.
    var timeScale = 1.0
    private(set) var unreadRetrySeconds = 3.0
    private func hedgeOpening() async {
        guard seededFromCache == 0, events.isEmpty else { return }
        let remaining = max(0, 1.5 * timeScale - PocketMetrics.ms(since: openedAt) / 1000)
        do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
        guard !Task.isCancelled, loading, snapshot == nil, events.isEmpty else { return }
        await refreshMirror(hedge: true)
    }
    private func pause(_ seconds: Double, scaled: Bool = true) async -> Bool {
        do { try await Task.sleep(for: .seconds(seconds * (scaled ? timeScale : 1))); return !Task.isCancelled } catch { return false }
    }
    // Whether the server's wait answer carries the seat's state (`pane`). A
    // server from before 2026-09-16 does not, and then the room keeps asking
    // for the whole snapshot as it always did.
    private(set) var serverSendsPane = false
    private(set) var snapshotReads = 0
    private(set) var ancillaryReads = 0
    private func waitLoop() async {
        var backoff = TalkBackoff()
        while !Task.isCancelled && ended == nil {
            if MirrorPolicy.shouldRead(mirrorState()) {
                guard await pause(1) else { return }
                continue
            }
            if mirrorAt != nil {
                await refresh()
                if mirrorAt != nil {
                    guard await pause(backoff.next()) else { return }
                } else {
                    backoff.reset()
                }
                continue
            }
            if needsFullSnapshot {
                if await refresh() { backoff.reset() }
                else { guard await pause(backoff.next()) else { return } }
                continue
            }
            guard loaded, snapshot?.source == "transcript" else {
                let delay = loaded ? (snapshot?.activity == nil ? 3.0 : 1.0) : unreadRetrySeconds
                guard await pause(delay), ended == nil else { return }
                await refresh()
                unreadRetrySeconds = loaded ? 3 : min(unreadRetrySeconds * 2, 30)
                continue
            }
            let cursor = history.maximumCursor ?? -1
            var waitQuery: [URLQueryItem] = [.init(name: "timeout", value: String(TalkPolling.waitTimeout))]
            if cursor >= 0 { waitQuery.append(.init(name: "cursor", value: String(cursor))) }
            let began = Date()
            var metricPhase = "request"
            let readRevision = activityRevision
            let agyAtRequest = snapshot?.agyIdentity
            let generation = conversationGeneration
            let revisionAtRequest = reloadRevision
            let readAnswerID = answerAttempt?.outcome == .delivered ? answerAttempt?.id : nil
            do {
                openingReads += 1
                openingInflight += 1
                PocketMetrics.readBegan("talk")
                let page: TalkWaitPage
                do {
                    defer { openingInflight -= 1; PocketMetrics.readEnded("talk") }
                    page = try await client.get("talk/\(sessionID)/wait", query: waitQuery)
                }
                #if DEBUG
                openingTrace?("wait-read")
                #endif
                let value = page.value
                guard !Task.isCancelled, ended == nil else { return }
                // Discard the whole reply, including pane, activity and any
                // retry hints, before touching the state of the new conversation.
                guard generation == conversationGeneration, revisionAtRequest == reloadRevision,
                      agyAtRequest == snapshot?.agyIdentity, mirrorAt == nil else { continue }
                metricPhase = "merge"
                #if DEBUG
                openingTrace?("merge")
                #endif
                let previousActivity = snapshot?.activity
                let switchReason = change(to: value.conversation, reason: value.reason)
                if let agyAtRequest {
                    // A full wait pool reports no identity. Keep the conversation and wait before polling it again.
                    if let retry = value.retryAfterMs {
                        if let pane = value.pane { apply(pane) }
                        else {
                            paneRevision += 1
                            applyAgyCapabilities(nil)
                        }
                        ancillaryErrors["wait"] = nil
                        backoff.reset()
                        guard await pause(Double(max(0, retry)) / 1000, scaled: false) else { return }
                        continue
                    }
                    // A partial acknowledgement cannot grant write capabilities.
                    let needsHistory = value.source == "terminal" || value.agyIdentity != agyAtRequest
                        || (value.changed && value.agentSessionId == nil)
                        || ["agyConversationUnbound", "agyConversationChanged", "agyRecordMissing",
                            "agyRecordBusy", "agyRecordUnsupported"].contains(value.reason ?? "")
                    if needsHistory {
                        requireFreshSnapshot(switchReason)
                        continue
                    }
                }
                if let switchReason {
                    requireFreshSnapshot(switchReason)
                    continue
                }
                conversation = conversation.learning(value.conversation)
                let sessionStatus = TalkSessionStatus.preferred(snapshot?.sessionStatus, value.sessionStatus)
                snapshot?.sessionStatus = sessionStatus
                if let pane = value.pane {
                    apply(pane)
                    if let readAnswerID, answerRoom.current(readAnswerID), answerAttempt?.outcome == .delivered {
                        let working = pane.uiState == "working" && pane.screenObserved != false && pane.agentStatusStale != true
                        resumedAnswerID = working ? readAnswerID : nil
                        updateAnswerResumeNotice()
                    }
                } else if agyAtRequest != nil {
                    paneRevision += 1
                    applyAgyCapabilities(nil)
                }
                receiveActivity(value.activity, readRevision: readRevision)
                let activityChanged = previousActivity != snapshot?.activity
                if value.changed {
                    guard let newest = value.events.lazy.compactMap(\.cursor).max(), newest > cursor else { throw ClientError.invalidResponse }
                    // A cursorless wait can be the first nonempty snapshot.
                    // A forward wait never describes the head already on screen.
                    if cursor < 0, events.isEmpty, nextBefore == nil {
                        liveHead = page.head
                    }
                    setEvents(value.events)
                    waitUpdates += 1
                    logger.info("native_wait_update session=\(self.sessionID, privacy: .public) count=\(value.events.count) cursor=\(newest)")
                }
                // Activity-only replies still advance an already echoed local message.
                if !value.changed {
                    placeWork(.none, previousCount: events.count)
                    persist()
                    reconcileMessages()
                }
                ancillaryErrors["wait"] = nil
                backoff.reset()
                if let retry = value.retryAfterMs {
                    // The server's watchers are full: it says when to come back.
                    guard await pause(Double(max(0, retry)) / 1000, scaled: false) else { return }
                    if !serverSendsPane { await refresh() }
                } else if !value.changed && !activityChanged && Date().timeIntervalSince(began) < 1 {
                    // The server cannot watch this seat (or is too old to): ask again shortly.
                    guard await pause(3) else { return }; await refresh()
                }
            } catch {
                if Task.isCancelled || ended != nil { return }
                guard generation == conversationGeneration, revisionAtRequest == reloadRevision,
                      mirrorAt == nil else { continue }
                failOpening(PocketMetrics.failure(error, phase: metricPhase))
                ancillaryErrors["wait"] = "更新: \(error.localizedDescription)"
                // A tailnet that is down stays down for a while: back off instead
                // of asking every three seconds.
                guard await pause(backoff.next()) else { return }
                await refresh()
            }
        }
    }
    private func receiveActivity(_ value: TalkActivity?, readRevision: Int) {
        let incoming = TalkActivity.date(value?.lastEventAt)
        let current = TalkActivity.date(snapshot?.activity?.lastEventAt)
        if let incoming, let current, incoming < current { return }
        // A slow snapshot must not erase work already seen by a newer wait.
        // A long poll begun earlier may still carry a strictly newer event.
        if readRevision != activityRevision {
            guard let incoming, current == nil || incoming > current! else { return }
        }
        activityRevision += 1
        let previous = workHistory.current?.activity
        snapshot?.activity = value
        workHistory.receive(value, at: .now, roomStartedAt: bornAt)
        if previous != workHistory.current?.activity { revision += 1 }
    }
    private func placeWork(_ change: TalkTimeline.History.Change, previousCount: Int) {
        guard workHistory.placementChanged || (change != .none && !workHistory.completed.isEmpty) else { return }
        let placed = workHistory.placed(in: events, change: change, previousCount: previousCount)
        workSummaries = placed.answers
        unplacedWork = placed.unplaced
    }
    private func apply(_ pane: TalkPane) {
        serverSendsPane = true
        guard snapshot != nil else { return }
        paneRevision += 1
        if let value = pane.status {
            snapshot?.status = value
            // A legacy pane without uiState must not retain a previous canonical state.
            snapshot?.uiState = pane.uiState
        } else if let value = pane.uiState { snapshot?.uiState = value }
        if snapshot?.agent == "agy" {
            applyAgyCapabilities(pane)
        } else {
            if let value = pane.canSend { snapshot?.canSend = value }
            if let value = pane.canUpload { snapshot?.canUpload = value }
            if let value = pane.canInterrupt { snapshot?.canInterrupt = value }
        }
        if let value = pane.screenObserved { snapshot?.screenObserved = value }
        if let value = pane.agentStatusStale { snapshot?.agentStatusStale = value }
    }
    private func applyAgyCapabilities(_ pane: TalkPane?) {
        snapshot?.canSend = pane?.canSend
        snapshot?.canUpload = pane?.canUpload
        snapshot?.canInterrupt = pane?.canInterrupt
    }
    private func auxiliaryLoop() async {
        while !Task.isCancelled && ended == nil {
            if MirrorPolicy.shouldRead(mirrorState()) {
                guard await pause(1) else { return }
                continue
            }
            let hasCard = question?.ask != nil || question?.picker != nil || question?.dialog != nil
            let interval = hasCard ? 3 : serverSendsPane
                ? TalkPolling.ancillaryInterval(status: snapshot?.status, pendingReservations: reservations.contains { $0.status == "pending" })
                : TalkPolling.askInterval(status: snapshot?.status)
            guard await pause(interval), ended == nil else { return }
            if MirrorPolicy.shouldRead(mirrorState()) || !loaded || needsFullSnapshot { continue }
            // A server that puts the seat's state on the wait answer keeps the
            // snapshot current by itself; only questions and reservations are
            // asked for. An older one needs the whole snapshot, as before.
            if serverSendsPane { await refreshAncillary() } else { await refresh() }
        }
    }
    private func change(to incoming: TalkConversationIdentity, reason: String?) -> ConversationChange? {
        let invalidated = reason == "agyConversationChanged"
        guard invalidated || conversation.match(incoming) == .different else { return nil }
        return ConversationChange(target: incoming, invalidated: invalidated)
    }

    private func requireLiveHead() {
        needsFullSnapshot = true
        reloadRevision += 1
    }
    private func requireFreshSnapshot(_ change: ConversationChange? = nil) {
        if let change { pendingChange = change }
        requireLiveHead()
        askEpoch += 1
    }

    // A new full read may confirm the original conversation, reveal a third
    // one, or omit the ID that made us ask. Only a positive match cancels the
    // switch. An explicit invalidation also applies when IDs are reused.
    private func replacesConversation(with value: TalkResponse, mirror: Bool = false) -> Bool {
        if value.reason == "agyConversationChanged" { return true }
        guard snapshot != nil else { return cachedRecord.map { !$0.matches(value) } ?? false }
        if !mirror, pendingChange?.invalidated == true { return true }
        switch conversation.match(value.conversation) {
        case .same: return false
        case .different: return true
        case .unknown: return mirror || mirrorAt != nil || pendingChange != nil
        }
    }

    /// The single boundary at which a reading position and its row state expire.
    private func acceptConversation(_ incoming: TalkConversationIdentity, replacing: Bool,
                                    mirror: Bool = false) {
        if replacing {
            if snapshot == nil, seededFromCache > 0 { historyGeneration += 1 }
            if showsHistory { conversationGeneration += 1 }
            olderError = nil
            workHistory = TalkWorkHistory()
            workSummaries = [:]
            unplacedWork = []
            let target = mirror ? nil : pendingChange?.target
            conversation = target?.learning(incoming) ?? incoming
            savedIdentity = nil
        } else {
            conversation = conversation.learning(incoming)
        }
        // Invalidation belongs to the old rows. A relay that has already
        // replaced them consumes it too. Still require a full live read.
        if !mirror || replacing { pendingChange = nil }
    }

    // A disjoint newest window can leave a gap after what the reader already
    // has. Keep both windows and use the new boundary to page through the gap.
    private func isBeyondTail(_ page: [TalkEvent]) -> Bool {
        guard let last = history.maximumCursor, let first = page.first?.cursor else { return false }
        return first > last
    }

    @discardableResult func refresh(fullSnapshot: Bool = false) async -> Bool {
        guard (!PocketStore.isTesting || testingReads), ended == nil, !loading, !loadingOlder,
              Destination.validID(sessionID) else { return false }
        if MirrorPolicy.shouldRead(mirrorState()) { await refreshMirror(); return false }
        watchOpening()
        loading = true; defer { loading = false }
        let applied: Bool
        do {
            applied = try await refreshSnapshot(full: fullSnapshot || needsFullSnapshot)
        } catch {
            if !Task.isCancelled && ended == nil { self.error = error.localizedDescription }
            applied = false
        }
        guard !Task.isCancelled, ended == nil, !needsFullSnapshot else { return false }
        await refreshAncillary()
        return applied && !needsFullSnapshot
    }
    func refreshMirror(hedge: Bool = false) async {
        let state = mirrorState()
        guard (!PocketStore.isTesting || testingReads), ended == nil, !mirrorBusy, !mirrorBase.isEmpty,
              Destination.validID(sessionID),
              hedge ? (state != .offline && state != .tailnetWaking && snapshot == nil && events.isEmpty
                       && (try? APIClient(base: mirrorBase)) != nil) : MirrorPolicy.shouldRead(state) else { return }
        mirrorBusy = true
        let readAnswer = answerCheckTicket
        let generation = conversationGeneration
        defer { mirrorBusy = false }
        do {
            let result: MirrorResult<TalkResponse> = try await MirrorClient(base: mirrorBase, session: client.session)
                .read("talk/\(sessionID)", hedge: hedge)
            let currentState = mirrorState()
            guard !Task.isCancelled, ended == nil, generation == conversationGeneration,
                  hedge ? (currentState != .offline && currentState != .tailnetWaking
                           && snapshot == nil && events.isEmpty) : MirrorPolicy.shouldRead(currentState) else { return }
            var fresh = result.value
            fresh.source = "transcript"
            // The relay ages the same copy on every poll. An unnamed transcript
            // cannot prove a disk match, but a replay of this exact window has
            // already been applied. Compare the received window, not merged rows.
            if let mirrorAt, mirrorAt == result.mirror.date, let snapshot,
               snapshot.conversation == fresh.conversation, snapshot.reason == fresh.reason,
               snapshot.events == fresh.events { return }
            let replace = replacesConversation(with: fresh, mirror: true)
            if replace || events.isEmpty || TalkTimeline.maxCursor(fresh.events) > maximumCursor {
                if replace || isBeyondTail(fresh.events) {
                    liveHead = nil
                }
                acceptConversation(fresh.conversation, replacing: replace, mirror: true)
                fresh.canSend = false
                fresh.nextBefore = nil
                fresh.atStart = true
                followAgyComposer(for: fresh)
                if snapshot?.agyIdentity != fresh.agyIdentity, snapshot != nil {
                    moveToAgyIdentity(fresh.agyIdentity, matching: readAnswer)
                }
                snapshot = fresh
                mirrorAt = result.mirror.date
                hedgePaint = hedge
                cachedAt = result.mirror.date
                olderError = nil
                loaded = true
                error = nil
                cachedRecord = nil
                setEvents(fresh.events, replacing: replace, force: true)
                persist(force: true)
            }
        } catch {
            // The phone's saved history remains visible when no relay copy exists.
        }
    }

    private func mirrorLoop() async {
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
            guard await pause(1) else { return }
        }
    }

    private func refreshSnapshot(full: Bool = false, answerCheck: AnswerCheckTicket? = nil,
                                 checkDeadline: TalkReadDeadline = .init()) async throws -> Bool {
        // Once the room holds lines, only what came after them is asked for. A
        // server without `after` ignores it and sends its newest page, which the
        // merge below takes the same way.
        let generation = conversationGeneration
        let cursor = maximumCursor
        // An explicitly unfinished full page without a token needs a new head.
        // Servers predating atStart still support ordinary forward reads.
        let missingHead = liveHead?.missingBoundary == true
        let incremental = !full && !missingHead && loaded && mirrorAt == nil && cursor > 0 && snapshot?.source == "transcript"
        var query: [URLQueryItem] = [.init(name: "limit", value: "50")]
        if incremental { query.append(.init(name: "after", value: String(cursor))) }
        snapshotReads += 1
        let readRevision = activityRevision
        let readPaneRevision = paneRevision
        let revisionAtRequest = reloadRevision
        let readAnswer = answerCheckTicket
        let readAnswerID = answerAttempt?.outcome == .delivered ? readAnswer.operation : nil
        let first = snapshotReads == 1
        openingReads += 1
        openingInflight += 1
        PocketMetrics.readBegan("talk")
        defer { openingInflight -= 1; PocketMetrics.readEnded("talk") }
        var value: TalkResponse
        do {
            if let answerCheck {
                value = try await client.checked("talk/\(sessionID)", query: query, deadline: checkDeadline,
                    valid: { [weak self] in self?.permitsOrdinaryRead(answerCheck) == true })
                guard checkDeadline.live, permitsOrdinaryRead(answerCheck) else { return false }
            } else { value = try await client.get("talk/\(sessionID)", query: query) }
        } catch {
            if let answerCheck, !checkDeadline.live || !permitsOrdinaryRead(answerCheck) { return false }
            guard generation == conversationGeneration, revisionAtRequest == reloadRevision else { return false }
            if Task.isCancelled {
                if !answerScreenActive { roomLeft() }
            } else {
                if agyConflictNeedsOverview {
                    switch error {
                    case ClientError.http(404), ClientError.server(404, _, _, _, _):
                        if try await recoverAgyRoute(revision: revisionAtRequest) { return false }
                    default: break
                    }
                }
                snapshotFailed(error, first: first)
                if case let ClientError.server(status, code, _, message, title) = error,
                   status == 410, code == "seatEnded" {
                    ended = message ?? error.localizedDescription
                    endedTitle = title
                    self.error = nil
                }
            }
            throw error
        }
        guard !Task.isCancelled, ended == nil, generation == conversationGeneration,
              revisionAtRequest == reloadRevision else { return false }
        #if DEBUG
        openingTrace?("snapshot")
        #endif
        // A legacy delta can omit source. Only infer it for an existing
        // transcript with no terminal payload.
        if value.source == nil, incremental, value.lines == nil { value.source = "transcript" }
        if incremental {
            let change = value.source == "transcript" ? change(to: value.conversation, reason: value.reason) : nil
            // A delta starts only on live rows. A relay window accepted while
            // it waited may have opened a gap and retired the live head. Only
            // a full read can supply that head or confirm a conversation switch.
            if change != nil || mirrorAt != nil {
                // Only a positively matched delta can keep an in-flight selection.
                // A new identity, invalidation or missing evidence still retires it.
                if change == nil, value.source == "transcript", conversation.match(value.conversation) == .same {
                    requireLiveHead()
                } else { requireFreshSnapshot(change) }
                return try await refreshSnapshot(full: true, answerCheck: answerCheck, checkDeadline: checkDeadline)
            }
        }
        let changedIdentity = replacesConversation(with: value)
        let agyIdentityChanged = snapshot?.agyIdentity != value.agyIdentity
        let temporary = value.agent != "agy" || (value.reason == "agyRecordBusy"
            && conversation.match(value.conversation) == .same)
        let keepTranscript = temporary && !changedIdentity && !events.isEmpty
            && snapshot?.source == "transcript" && value.source == "terminal"
        let switchedSource = snapshot != nil && snapshot?.source != value.source && !keepTranscript
        let replace = changedIdentity || switchedSource
        // A complete Antigravity reread (including recovery from a refused
        // operation) is authoritative even if it removed rows. A bounded
        // latest page still has older history, which the reader may be in.
        let completeAgy = full && value.agent == "agy" && value.source == "transcript"
            && value.head.atStart
        if answeredAt == nil, seededFromCache > 0 {
            // Compare by the same key the merge uses, before it runs.
            let before = Set(events.map(\.stableKey))
            let after = Set(value.events.map(\.stableKey))
            settleKept = before.intersection(after).count
            settleAdded = after.subtracting(before).count
            settleDropped = before.subtracting(after).count
        }
        var fresh = value
        fresh.sessionStatus = changedIdentity ? value.sessionStatus : TalkSessionStatus.preferred(snapshot?.sessionStatus, value.sessionStatus)
        if !changedIdentity && value.appKind == nil { fresh.appKind = snapshot?.appKind }
        if keepTranscript {
            fresh.source = "transcript"
            fresh.lines = nil
            // This display still names the retained transcript. A temporary
            // terminal view may lack its ID. Never fill in agy write fields.
            if value.agent != "agy", value.conversation.sessionID == nil {
                fresh.agentSessionId = conversation.sessionID
            }
        }
        if !changedIdentity && readPaneRevision < paneRevision {
            fresh.status = snapshot?.status
            fresh.uiState = snapshot?.uiState
            if value.agent == "agy" {
                fresh.canSend = snapshot?.canSend
                fresh.canUpload = snapshot?.canUpload
                fresh.canInterrupt = snapshot?.canInterrupt
            } else {
                fresh.canUpload = snapshot?.canUpload ?? fresh.canUpload
                fresh.canInterrupt = snapshot?.canInterrupt ?? fresh.canInterrupt
            }
            fresh.screenObserved = snapshot?.screenObserved
            fresh.agentStatusStale = snapshot?.agentStatusStale
        }
        fresh.activity = changedIdentity ? nil : snapshot?.activity
        // Forward deltas never describe the head. A full page overlapping
        // our current window also leaves the reader's older boundary intact.
        let takeHead = replace || completeAgy || !loaded || (!incremental && !keepTranscript &&
            (snapshot?.source != "transcript" || liveHead == nil || missingHead
             || (liveHead?.before == nil && events.isEmpty) || isBeyondTail(value.events)))
        if takeHead {
            liveHead = value.head
            olderError = nil
        } else {
            fresh.nextBefore = liveHead?.before
            fresh.atStart = liveHead?.atStart
        }
        let verifiedCache = cachedRecord?.agent == "agy" && !replace ? cachedRecord?.events : nil
        acceptConversation(value.conversation, replacing: replace)
        followAgyComposer(for: fresh)
        if agyIdentityChanged {
            if snapshot != nil { moveToAgyIdentity(fresh.agyIdentity, matching: readAnswer) }
            else if answerAttempt != nil, answerAttempt?.agyFingerprint == nil { resetAgySelection(matching: readAnswer) }
        } else if snapshot == nil, answerAttempt?.agyFingerprint != nil {
            resetAgySelection(matching: readAnswer)
        }
        // Empty terminal to empty transcript also establishes a baseline,
        // even though neither the rows nor the activity changed.
        let beginsHistory = !showsHistory && fresh.source == "transcript"
        observeLiveTarget(fresh)
        snapshot = fresh
        needsFullSnapshot = false
        agyConflictNeedsOverview = false
        cachedRecord = nil
        if let readAnswerID, answerRoom.current(readAnswerID), answerAttempt?.outcome == .delivered {
            let working = value.uiState == "working" || (value.uiState == nil && value.status == "working")
            resumedAnswerID = working && value.screenObserved != false && value.agentStatusStale != true ? readAnswerID : nil
            updateAnswerResumeNotice()
        }
        parsedFreshStart = fresh.source == "transcript" ? nil
            : TalkFreshStart.parse(lines: fresh.lines ?? [], agent: fresh.agent)
        // A hedge only fills an empty room while its first live page is in flight.
        // Its tail is provisional even for the same conversation. Replace the
        // saved copy immediately too, without retiring the reader's generation.
        let replaceHedge = hedgePaint && value.source == "transcript"
        if replaceHedge { savedIdentity = nil }
        mirrorAt = nil
        hedgePaint = false
        receiveActivity(value.activity, readRevision: readRevision)
        if let verifiedCache {
            setEvents(TalkTimeline.merge(older: verifiedCache, newer: value.events), replacing: true, force: !loaded)
        } else {
            setEvents(value.events, replacing: replace || completeAgy || replaceHedge, force: !loaded || beginsHistory)
        }
        loaded = true; error = nil
        if answeredAt == nil {
            PocketMetrics.record("talk_answer", ms: PocketMetrics.ms(since: openedAt), session: sessionID,
                                 extra: ["cached": .flag(seededFromCache > 0), "tap": .flag(openedFromTap), "attempt": .text(attempt)])
            // A successful empty room has no row whose onAppear could end the opening.
            if events.isEmpty { paintOpening(empty: true) }
        }
        mark(&answeredAt)
        PocketMetrics.freshened("talk", session: sessionID)
        logger.info("native_snapshot session=\(self.sessionID, privacy: .public) events=\(self.events.count) source=\(value.source ?? "", privacy: .public) after=\(incremental)")
        // More than a page arrived while the room was away: keep reading forward.
        if incremental, !replace, value.hasMore == true, maximumCursor > cursor {
            return try await refreshSnapshot(answerCheck: answerCheck, checkDeadline: checkDeadline)
        }
        return true
    }
    private func refreshAncillary() async {
        guard (!PocketStore.isTesting || testingReads), ended == nil, Destination.validID(sessionID) else { return }
        ancillaryReads += 1
        let currentAgent = TalkSlashCatalog.agent(for: snapshot?.agent)
        if slash.agent != currentAgent { slash.agent = currentAgent }
        let agyAtRequest = snapshot?.agyIdentity
        let revisionAtRequest = reloadRevision
        async let reservationResult = result { try await self.client.get("reservations", query: [.init(name: "session", value: self.sessionID)], as: TalkReservations.self) }
        async let selection: Void = refreshSelection()
        await selection
        let reservation = await reservationResult
        guard !Task.isCancelled, ended == nil, agyAtRequest == snapshot?.agyIdentity,
              revisionAtRequest == reloadRevision else { return }
        switch reservation {
        case .success(let value):
            let dry = reservations.filter { $0.id.hasPrefix("dry-") }
            reservations = value.reservations.filter { $0.status != "canceled" } + dry
            reconcileReservations(listed: value.reservations)
            ancillaryErrors["reservations"] = nil
        case .failure(ClientError.http(404)):
            // Servers before 2026-12-11 answered 404 for a seat with no list yet
            // (a starting Claude seat, any Codex or agy terminal). The seat itself
            // is judged by the talk read, so this shows nothing under the talk.
            reservations = reservations.filter { $0.id.hasPrefix("dry-") }
            ancillaryErrors["reservations"] = nil
        case .failure(let error): ancillaryErrors["reservations"] = "送信状況: \(error.localizedDescription)"
        }
    }
    /// Applies /ask as soon as it arrives, independently of reservation latency.
    func refreshSelection(preservingResult: Bool = false, check: AnswerCheckTicket? = nil, timeout: TimeInterval = 3,
                          within limit: TalkReadDeadline? = nil) async {
        let deadline = limit ?? TalkReadDeadline(seconds: min(3, timeout))
        let receipt = check?.receipt
        guard receipt == receiptID, !Task.isCancelled, !leftRoom, ended == nil, Destination.validID(sessionID),
              agyWriteAllowed, !asking, !pickerSending else { return }
        let ticket = answerCheckTicket
        if check == nil {
            guard canReadSelection else { deferredSelection = true; return }
            deferredSelection = false
        }
        if preservingResult { preservingSelectionReads += 1 }
        defer { if preservingResult { preservingSelectionReads -= 1 } }
        // A poll may supersede the immediate reread before it returns.
        let preserveResult = preservingResult || preservingSelectionReads > 0
        selectionReadID += 1
        let readID = selectionReadID, epoch = askEpoch, room = answerRoom
        let poll = check == nil ? room.startPoll() : nil
        let serial = poll?.serial ?? room.startRead()
        defer { poll?.completion.continuation.finish() }
        if receipt != nil { emptyReceipt = nil }
        let operation = answerAttempt?.id, version = answerRoom.version
        func applicable() -> Bool {
            !Task.isCancelled && !leftRoom && ended == nil && readID == selectionReadID && epoch == askEpoch
                && room === answerRoom && room.readSerial == serial
                && !asking && !pickerSending && version == answerRoom.version && answerRoom.current(operation)
                && (check.map(permitsCheck) ?? permitsOrdinaryRead(ticket))
        }
        do {
            var response = try await readSelection(check: check, ticket: ticket, deadline: deadline)
            guard deadline.live else { throw URLError(.timedOut) }
            if applicable(), response.value.competingOperations, check == nil {
                // Revoke the old controls immediately. Retry once within this
                // read, without allowing either half of a mixed frame to act.
                applySelection(response.value)
                guard applicable() else { return }
                response = try await readSelection(check: check, ticket: ticket, deadline: deadline)
            }
            guard deadline.live else { throw URLError(.timedOut) }
            let value = response.value
            guard applicable() else { return }
            if let receipt, value.permitsOrdinaryInput { emptyReceipt = receipt }
            applySelection(value, receivedAt: response.receivedAt, preservingResult: preserveResult)
            if value.permitsOrdinaryInput && applicable() {
                poll?.completion.continuation.yield(true)
            }
            ancillaryErrors["ask"] = nil
        } catch ClientError.http(404) {
            if receipt == nil && applicable() {
                ancillaryErrors["ask"] = answerBlocked ? TalkAnswerCopy.readFailed : nil
                if answerBlocked { answerNotice = TalkAnswerCopy.readFailed }
            }
        } catch {
            if receipt == nil && applicable() {
                ancillaryErrors["ask"] = error.localizedDescription
                if deadline.live && error is DecodingError {
                    // Do not leave a previously actionable card on screen after
                    // an unreadable target or eligibility response.
                    resetDialogConfirmation()
                    question = nil
                    answerNeedsPC = true
                    questionRevision += 1
                    revision += 1
                }
                if answerBlocked || answerNeedsPC { answerNotice = TalkAnswerCopy.readFailed }
            }
        }
    }
    private func pcAnswerReason(_ value: TalkAskResponse) -> String? {
        if answerAttempt?.message == TalkAskFreeCopy.left, !value.permitsOrdinaryInput,
           value.ask.map({ answerAttempt?.matches($0, in: value) == false }) != true {
            return TalkAskFreeCopy.left
        }
        if value.competingOperations || (value.invalidRequestID && value.ask != nil) { return TalkAnswerCopy.readFailed }
        if value.ask != nil, !value.permitsCardAnswer, value.answerBlockedReason == nil,
           let refusal = answerRoom.refusal(for: value) { return refusal }
        let requiresPC = value.pcRequired == true || value.hasDeliveryHold
            || (value.ask != nil && !value.permitsCardAnswer)
        if waitingForReceipt { return requiresPC ? TalkAnswerCopy.blocked(value.answerBlockedReason) : nil }
        if requiresPC || (!value.closedExplanation && value.blocksAnswer
            && (value.ask != nil || answerAttempt?.outcome == .rejected
                || value.answerBlockedReason == "conversationUnavailable")) {
            let reason = TalkAnswerCopy.blocked(value.answerBlockedReason)
            if var attempt = answerAttempt, attempt.outcome == .rejected, attempt.refusedFingerprint == nil,
               let original = attempt.originalFingerprint {
                attempt.refusedFingerprint = original
                attempt.message = reason
                setAnswerAttempt(attempt)
            }
            return reason
        }
        if value.ask != nil { return answerRoom.refusal(for: value, fresh: true) }
        if let attempt = answerAttempt, attempt.refusedFingerprint != nil,
           !value.permitsOrdinaryInput { return attempt.message }
        return nil
    }
    private func applySelection(_ value: TalkAskResponse, receivedAt: Double = ProcessInfo.processInfo.systemUptime,
                                preservingResult: Bool = false) {
        answerRoom.observe(value)
        if !value.permitsOrdinaryInput { pendingReview = nil }
        // The immediate reread and reads begun while it is in flight retain the result.
        if !preservingResult && value.ask == nil && value.picker == nil && value.dialog == nil {
            if let result = selectionResult, mutationError == result { mutationError = nil }
            selectionResult = nil
        }
        if answerBlocked && value.available == false {
            if !waitingForReceipt { answerNotice = TalkAnswerCopy.readFailed }
            return
        }
        let requestChanged = value.answerRequestID != nil && question?.answerRequestID != nil
            && value.answerRequestID != question?.answerRequestID
        if requestChanged { vimKey = nil; refusalKey = nil }
        answerRoom.clearSuccessOnTransition(to: value)
        let restriction = pcAnswerReason(value)
        if answerNeedsPC && restriction == nil && !waitingForReceipt { answerNotice = nil }
        answerNeedsPC = restriction != nil
        if let restriction {
            resetDialogConfirmation()
            if !waitingForReceipt { answerNotice = restriction }
        } else if let attempt = answerAttempt {
            let newCard = value.ask.map { !attempt.matches($0, in: value) } == true
            let otherRequest = attempt.requestID != nil && value.answerRequestID != nil
                && attempt.requestID != value.answerRequestID
            let matchingHistory = value.available == true && attempt.requestID != nil
                && value.lastAnswer?.requestId == attempt.requestID && value.lastAnswer?.result == "delivered"
            let confirmed = matchingHistory && value.pcRequired != true
                && (value.deliveryState == nil || value.deliveryState == "received")
            // A historical receipt is also returned beside an unrelated picker,
            // review or fallback keypad. Decide what owns the screen first.
            let successor = value.ask == nil && value.deliveryState != "unknown" && ((value.hasOperation && (matchingHistory || attempt.outcome == .delivered))
                || (otherRequest && (value.pending != nil || value.hasOperation || attempt.outcome == .delivered)))
            if answerRoom.permitManualChoice(attempt, for: value) {
                answerAwaitingSelection = false
                answerNotice = "前の回答は送信されていません。回答を選び直してください。"
                questionRevision += 1
                setAnswerAttempt(nil)
            } else if answerRoom.interruptedPost == attempt.id, value.ask != nil, !otherRequest,
                      value.deliveryState != "advanced" && value.deliveryState != "next" {
                // A different step or missing proof does not resolve this POST.
                answerNotice = TalkAnswerCopy.unconfirmed
            } else if attempt.outcome == .rejected && value.permitsOrdinaryInput {
                answerAwaitingSelection = false
                answerNotice = nil
                setAnswerAttempt(nil)
            } else if value.ask != nil && attempt.legacyCleared == true {
                // A legacy server has no identity. Once the prompt has actually
                // disappeared, a new identical prompt is answerable again.
                answerAwaitingSelection = false
                answerNotice = nil
                setAnswerAttempt(nil)
            } else if successor && (waitingForReceipt || attempt.outcome == .delivered || attempt.sentWithoutReceipt == true) {
                if matchingHistory || otherRequest { answerRoom.preventRepost(attempt) }
                answerAwaitingSelection = false
                answerNotice = matchingHistory || attempt.outcome == .delivered ? nil : TalkAnswerCopy.changed
                setAnswerAttempt(nil)
            } else if (waitingForReceipt || (attempt.outcome == .unconfirmed && confirmed)) && !newCard {
                // A closed explanation may describe a later unsuccessful request.
                // Acknowledge the known operation as history, never the latest screen.
                if !otherRequest && confirmed && value.ask == nil && !value.hasOperation
                    && (value.pending == nil || value.closedExplanation) {
                    answerAwaitingSelection = false
                    recordDelivery(attempt, historical: value.closedExplanation)
                }
            } else if let next = value.ask {
                if !newCard {
                    if attempt.permitsRetryAfterRead {
                        answerAwaitingSelection = false
                        answerNotice = "最新の質問を確認しました。回答を選び直して送信できます。"
                        setAnswerAttempt(nil)
                    } else if attempt.outcome == .delivered {
                        answerNotice = "同じ質問が表示されています。重ねて送らず、もう一度確かめてください。"
                    } else { answerNotice = attempt.message }
                } else {
                    answerAwaitingSelection = false
                    switch attempt.outcome {
                    case .advanced:
                        answerNotice = next.kind == "review" ? TalkAnswerCopy.review : TalkAnswerCopy.nextQuestion
                    case .delivered:
                        answerNotice = nil
                    case .unconfirmed:
                        if otherRequest || value.answerRequestID == nil { answerRoom.preventRepost(attempt) }
                        answerNotice = matchingHistory && otherRequest && value.deliveryState == "next"
                            ? "新しい質問を確かめてください。" : (confirmed ? nil : TalkAnswerCopy.changed)
                    case .rejected:
                        answerNotice = "質問が変わりました。最新の内容を確認してください。"
                    }
                    setAnswerAttempt(nil)
                }
            } else if value.permitsOrdinaryInput
                        || (attempt.outcome == .delivered && value.available == true && !value.hasOperation
                            && value.pending == nil && value.deliveryState == nil && !value.blocksAnswer) {
                answerAwaitingSelection = false
                if attempt.outcome == .delivered {
                    if attempt.requestID == nil && attempt.agyFingerprint == nil && attempt.legacyCleared != true {
                        var cleared = attempt
                        cleared.legacyCleared = true
                        setAnswerAttempt(cleared)
                    }
                    answerRoom.success(value.closedExplanation ? TalkAnswerCopy.previous : attempt.message, for: attempt.id)
                } else {
                    if attempt.outcome == .unconfirmed { answerRoom.preventRepost(attempt) }
                    answerNotice = attempt.sentWithoutReceipt == true ? TalkAnswerCopy.submittedWaiting
                        : "質問待ちは解消しました。最終回答が届いたか確認できません。"
                    setAnswerAttempt(nil)
                }
            }
        } else if value.ask != nil && (value.fingerprint != question?.fingerprint || requestChanged) {
            if !requestChanged, let key = refusalKey, value.ask.map(TalkAnswerCopy.questionKey) == key {
                // The same question under a new fingerprint: the refusal still stands.
            } else { answerNotice = nil; refusalKey = nil }
        }
        let changed = value.picker != question?.picker
        let dialogChanged = value.dialog?.fingerprint != question?.dialog?.fingerprint
            || (value.dialog != nil) != (question?.dialog != nil)
        let pendingChanged = value.pending != question?.pending
        let dialogCountChanged = (value.dialog?.lines?.count ?? 0) != (question?.dialog?.lines?.count ?? 0)
        let selectionChanged = changed || dialogChanged || dialogCountChanged || pendingChanged || value.fingerprint != question?.fingerprint
            || (value.ask != nil) != (question?.ask != nil) || selectionRejected || requestChanged
        if (value.fingerprint != question?.fingerprint || requestChanged) && value.ask != nil || changed && value.picker != nil
            || dialogChanged && value.dialog != nil || pendingChanged && value.pending != nil { questionRevision += 1 }
        if dialogChanged || value.ask != nil || value.picker != nil { resetDialogConfirmation() }
        let becameVisible = value.ask == nil && value.picker != nil && question?.ask != nil
        if value.ask == nil && value.picker != nil && (changed || becameVisible) { pickerReceivedAt = receivedAt }
        question = value; selectionRejected = false
        reconcileFreeDraft(value)
        if let key = refusalKey, value.ask.map(TalkAnswerCopy.questionKey) != key {
            refusalKey = nil
            if let notice = answerNotice, TalkAskFreeCopy.refusals.contains(notice) { answerNotice = nil }
        }
        if let key = vimKey, value.ask.map(TalkAnswerCopy.questionKey) != key { vimKey = nil }
        updateAnswerResumeNotice()
        if selectionChanged { revision += 1 }
    }
    private func recordDelivery(_ attempt: TalkAnswerAttempt, historical: Bool = false) {
        answerRoom.preventRepost(attempt)
        var delivered = attempt
        delivered.outcome = .delivered
        delivered.checksReceipt = nil
        delivered.message = historical ? TalkAnswerCopy.previous
            : attempt.requestID == nil ? TalkAnswerCopy.submittedWaiting : TalkAnswerCopy.received
        setAnswerAttempt(delivered)
        answerRoom.success(delivered.message, for: attempt.id)
        discardFreeDraft()
        deliveryRevision += 1
    }
    private func setAnswerAttempt(_ attempt: TalkAnswerAttempt?) {
        answerRoom.replace(attempt, matching: answerAttempt?.id)
    }
    private func updateAnswerResumeNotice() {
        guard !leftRoom, let resumedAnswerID, answerRoom.current(resumedAnswerID),
              answerAttempt?.outcome == .delivered, !answerBlocked,
              question?.ask == nil, question?.hasOperation != true,
              question?.pending == nil || question?.closedExplanation == true else { return }
        answerRoom.success(question?.closedExplanation == true ? TalkAnswerCopy.previous : TalkAnswerCopy.resumed,
                           for: resumedAnswerID)
        setAnswerAttempt(nil)
    }
    // A live /ask read already under way can still describe this room while
    // its history comes from the mirror. Only live rooms may write.
    private var presentedRoom: Bool {
        !leftRoom && ended == nil && answerCovers.isEmpty
            && (!tracksAnswerScreen || (answerScreenActive && answerRoom.activeScreen === self))
    }
    private var ownsScreen: Bool { presentedRoom && mirrorAt == nil }

    var activeKeyboardTarget: KeyboardTarget? { ownsScreen && terminalNotice == nil ? keyboardTarget : nil }

    // Capture at display time, not after an asynchronous button action starts.
    struct KeyboardTarget: Equatable, Sendable {
        let session: String
        let screen: AnswerCheckTicket
        let conversation: TalkConversationIdentity?
        let terminal: String?
        let pin: TalkTerminalTarget?
        let generation: Int
        let request: String?
        let pending: TalkPendingQuestion?
    }
    var keyboardTarget: KeyboardTarget {
        KeyboardTarget(session: sessionID, screen: answerCheckTicket, conversation: snapshot?.conversation,
                       terminal: snapshot?.terminalSessionId, pin: snapshot?.terminalTarget, generation: conversationGeneration,
                       request: question?.answerRequestID, pending: question?.pending)
    }
    private func canUseKeyboard(_ target: KeyboardTarget?, owner: TalkAnswerRoom, epoch: Int,
                                operation: TalkPickerOperation, lease: String) -> Bool {
        guard !Task.isCancelled, owner === answerRoom, ownsScreen, epoch == askEpoch,
              terminalNotice == nil, agyWriteAllowed, keyboardTarget == target, owner.claimKey(lease) else { return false }
        switch operation {
        case .interrupt:
            return interrupting && !questionOpen && !pickerSending && workingForInterrupt
                && snapshot?.offersInterrupt == true && snapshot?.screenObserved != false
                && snapshot?.agentStatusStale != true
        case .dialogKey(let key, let shown):
            return pickerSending && dialog == shown && shown.offers(key)
        case .key(_, let shown), .row(_, let shown):
            return pickerSending && picker == shown
        }
    }

    func pickerKey(_ key: String, displayed: TalkPicker? = nil, displayedAgy: TalkAgyIdentity? = nil, target shown: KeyboardTarget? = nil) async {
        guard ownsScreen, shown == nil || shown == keyboardTarget, !answerRoom.blocksKey, !answerRoom.keyBusy else { return }
        guard isDisplayedAgyCurrent(displayedAgy), let picker else { return }
        await operatePicker(.key(key, displayed ?? picker))
    }
    func pickerRow(_ number: Int, displayed: TalkPicker? = nil, displayedAgy: TalkAgyIdentity? = nil, target shown: KeyboardTarget? = nil) async {
        guard ownsScreen, shown == nil || shown == keyboardTarget, !answerRoom.blocksKey, !answerRoom.keyBusy else { return }
        guard isDisplayedAgyCurrent(displayedAgy), let picker else { return }
        await operatePicker(.row(number, displayed ?? picker))
    }
    func dialogKey(_ action: TalkDialogAction, displayed: TalkDialog?, displayedAgy: TalkAgyIdentity? = nil, target shown: KeyboardTarget? = nil) async {
        guard ownsScreen, shown == nil || shown == keyboardTarget, !answerRoom.blocksKey, !answerRoom.keyBusy else { return }
        switch action {
        case .key(let key):
            await dialogKey(key, displayed: displayed, displayedAgy: displayedAgy)
        case .move(let choice, _), .answer(let choice):
            guard let displayed, isDisplayedAgyCurrent(displayedAgy), agyWriteAllowed,
                  !pickerSending, !answerRoom.blocksKey, ended == nil else { return }
            resetDialogConfirmation()
            guard displayed == dialog, pendingQuestion == choice.pending,
                  choice.pending.dialogMatch(displayed.lines ?? []) == .selected(question: choice.question, option: choice.option) else {
                reportSelectionResult(TalkSelectCopy.screenChanged)
                await refreshSelection(preservingResult: true)
                return
            }
            if case .move(_, let index) = action {
                guard let move = choice.move(to: index), displayed.offers(move.key) else { return }
                await operatePicker(.dialogKey(move.key, displayed), move: move)
            } else if displayed.offers("enter"), displayed.fingerprint?.isEmpty == false {
                // Only the explicit button naming the verified choice may skip arming Enter.
                await operatePicker(.dialogKey("enter", displayed))
            }
        }
    }
    func dialogKey(_ key: String, displayed: TalkDialog? = nil, displayedAgy: TalkAgyIdentity? = nil, target shown: KeyboardTarget? = nil) async {
        guard ownsScreen, shown == nil || shown == keyboardTarget, !answerRoom.blocksKey, !answerRoom.keyBusy else { return }
        guard isDisplayedAgyCurrent(displayedAgy), agyWriteAllowed, !pickerSending, !asking,
              !answerRoom.blocksKey, let dialog else { return }
        let target = displayed ?? dialog
        guard target == dialog else {
            resetDialogConfirmation()
            reportSelectionResult(TalkSelectCopy.screenChanged)
            await refreshSelection(preservingResult: true)
            return
        }
        guard target.offers(key) else { return }
        if key == "enter" {
            guard let fingerprint = target.fingerprint, !fingerprint.isEmpty else { return }
            if !dialogConfirmation.permits(fingerprint) {
                announce(TalkSelectCopy.confirmClear)
                dialogExpiry?.cancel()
                dialogExpiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.dialogConfirmation.reset()
                }
                return
            }
        }
        resetDialogConfirmation()
        await operatePicker(.dialogKey(key, target))
    }
    private func resetDialogConfirmation() {
        dialogConfirmation.reset(); dialogExpiry?.cancel()
    }
    private func operatePicker(_ operation: TalkPickerOperation, move: TalkDialogChoice.Move? = nil) async {
        let lease = UUID().uuidString, owner = answerRoom
        guard ownsScreen, agyWriteAllowed, !pickerSending, !interrupting, owner.claimKey(lease) else { return }
        defer { owner.releaseKey(lease) }
        let agyIdentity = snapshot?.agyIdentity
        guard agyIdentity == nil || operation.suffix == "key" else { return }
        let expectedFingerprint: String?
        switch operation {
        case .dialogKey:
            guard let dialog else { return }
            expectedFingerprint = dialog.fingerprint
        case .key, .row:
            guard let picker else { return }
            expectedFingerprint = picker.fingerprint
        case .interrupt: return
        }
        guard operation.fingerprint == expectedFingerprint else {
            reportSelectionResult(TalkSelectCopy.screenChanged)
            await refreshSelection(preservingResult: true)
            return
        }
        askEpoch += 1; pickerSending = true
        let epoch = askEpoch, target = keyboardTarget, deadline = TalkReadDeadline.composer()
        var readAgain = false
        var preservingResult = false
        do {
            // Hold the same write lock and epoch across the entire tap. Both endpoints
            // are validated option indices, so the loop is shorter than the list.
            var next = operation
            for step in 1...(move?.steps ?? 1) {
                let stepOperation = next
                let valid: @MainActor @Sendable () -> Bool = { [weak self] in
                    deadline.live && self?.canUseKeyboard(target, owner: owner, epoch: epoch,
                                                          operation: stepOperation, lease: lease) == true
                }
                guard valid() else { readAgain = true; break }
                let reply = try await mutations.performPicker(stepOperation, agyIdentity: agyIdentity,
                                                             terminalTarget: target.pin, deadline: deadline, beforePost: valid)
                guard valid() else { readAgain = true; break }
                applySelection(TalkAskResponse(available: true, fingerprint: nil, ask: nil,
                                               picker: reply.picker, dialog: reply.dialog, pending: question?.pending,
                                               requestId: target.request))
                readAgain = reply.picker == nil && reply.dialog == nil
                mutationError = nil
                guard let move else { break }
                // Verify the last step as well. Never infer a cursor from a successful POST.
                guard !Task.isCancelled, reply.sent == true, let current = dialog,
                      current.fingerprint?.isEmpty == false, current.fingerprint != next.fingerprint,
                      pendingQuestion == move.choice.pending,
                      move.choice.pending.dialogMatch(current.lines ?? []) == move.expected(after: step),
                      step == move.steps || current.offers(move.key) else {
                    reportSelectionResult(TalkSelectCopy.screenChanged)
                    readAgain = true; preservingResult = true
                    break
                }
                next = .dialogKey(move.key, current)
            }
        } catch where target != keyboardTarget || !ownsScreen {
            readAgain = true
        } catch where agyIdentity != nil && TalkAgyIdentity.wasRejected(error) {
            recoverAgyConversation(afterConflict: true)
        } catch {
            readAgain = true
            preservingResult = true
            resetDialogConfirmation()
            switch error {
            case TalkWriteError.response(409, "targetChanged"):
                rejectTerminalTarget()
                reportSelectionResult(TalkComposerScreen.PromptIssue.target.explanation)
            case TalkWriteError.response(409, "pickerChanged"), TalkWriteError.response(409, "dialogChanged"):
                reportSelectionResult(TalkSelectCopy.screenChanged)
            default: reportSelectionResult(TalkSelectCopy.failed)
            }
            failureRevision += 1
        }
        pickerSending = false
        if readAgain { await refreshSelection(preservingResult: preservingResult) }
    }
    func interrupt(displayedAgy: TalkAgyIdentity? = nil, target shown: KeyboardTarget? = nil) async {
        guard ownsScreen, shown == nil || shown == keyboardTarget, !answerRoom.blocksKey, !answerRoom.keyBusy else { return }
        guard isDisplayedAgyCurrent(displayedAgy), canInterrupt else { return }
        let owner = answerRoom, lease = UUID().uuidString
        guard owner.claimKey(lease) else { return }
        defer { owner.releaseKey(lease); interrupting = false }
        let agyIdentity = snapshot?.agyIdentity, target = keyboardTarget, epoch = askEpoch
        let deadline = TalkReadDeadline()
        let valid: @MainActor @Sendable () -> Bool = { [weak self] in
            deadline.live && self?.canUseKeyboard(target, owner: owner, epoch: epoch, operation: .interrupt, lease: lease) == true
        }
        interrupting = true
        let started = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await mutations.performPicker(.interrupt, agyIdentity: agyIdentity,
                                                  terminalTarget: target.pin, deadline: deadline, beforePost: valid)
            guard valid() else { return }
            mutationError = nil
            await refresh()
        } catch where !valid() {
            return
        } catch where agyIdentity != nil && TalkAgyIdentity.wasRejected(error) {
            recoverAgyConversation(afterConflict: true)
        } catch {
            if case TalkWriteError.response(409, "targetChanged") = error {
                rejectTerminalTarget()
                mutationError = TalkComposerScreen.PromptIssue.target.explanation
                announce(TalkComposerScreen.PromptIssue.target.explanation)
            } else if case TalkWriteError.response(409, "notWorking") = error { mutationError = TalkSelectCopy.stopped }
            else { mutationError = TalkSelectCopy.failed }
            failureRevision += 1
        }
        owner.releaseKey(lease)
        let remaining = max(0, 2 - (ProcessInfo.processInfo.systemUptime - started))
        try? await Task.sleep(for: .seconds(remaining))
    }
    func insertSlash(_ entry: TalkSlashEntry) {
        guard entry.selectable else { return }
        slash.remember(entry)
        // Completed in the words the input shows; the attachment lines go back after them.
        saveDraft(fullDraft(typed: slash.inserting(entry, in: shownDraft(draft))))
        localDraftRevision += 1
    }
    func pickerPainted() {
        guard let start = pickerReceivedAt else { return }
        TalkSelectMetrics.shared.pickerPainted(since: start)
    }
    private func setEvents(_ page: [TalkEvent], replacing: Bool = false, force: Bool = false) {
        let known = maximumCursor, count = events.count
        let change: TalkTimeline.History.Change
        if replacing {
            if events != page {
                history = TalkTimeline.History(page)
                change = .revised
            } else { change = .none }
        } else {
            change = page.isEmpty ? .none : history.add(page, older: false)
        }
        let previousTotal = arrivals.total
        arrivals.record(history, from: .newest, conversation: conversationGeneration)
        if force || change != .none || arrivals.total != previousTotal { revision += 1 }
        if loaded, maximumCursor > known, known > 0 || TalkLaunch.measuring {
            // No old line can exceed the previous maximum. Only measure the
            // normalized arrivals, including the tail of a corrected window.
            let arrived = Date()
            for event in history.events(after: known) where (event.cursor ?? 0) > known {
                guard let at = event.date else { continue }
                let gap = arrived.timeIntervalSince(at) * 1000
                if TalkLaunch.measuring { receiveMs.append(Int(gap)) }
                guard known > 0, gap >= 0, gap <= 600_000 else { continue }
                PocketMetrics.record("recv", ms: (gap * 10).rounded() / 10, session: sessionID, extra: ["role": .text(event.role)])
            }
            if TalkLaunch.measuring { receiveMs = Array(receiveMs.suffix(20)) }
        }
        placeWork(change, previousCount: count)
        historyChanged(change, previousCount: count)
        persist()
        reconcileMessages()
    }
    /// Every commit of the rows passes here: the saved copy, the newest side and
    /// older pages. The conversation is already decided (acceptConversation).
    private func historyChanged(_ change: TalkTimeline.History.Change, previousCount: Int) {
        if change != .none { historyRevision += 1 }
        // A reader's fold and plain-text choices belong to one conversation and to
        // rows that still exist (review I15, I16).
        viewMemory.update(conversation: conversationGeneration, rows: rows, change: change)
        updateLaunchUsers(change, previousCount: previousCount)
    }
    private func updateLaunchUsers(_ change: TalkTimeline.History.Change, previousCount: Int) {
        guard launch != nil, change != .none else { return }
        let added = events.count - previousCount
        let users: [TalkEvent]
        switch change {
        case .appended: users = events.suffix(added).filter { $0.role == "user" }; launchUsers += users
        case .prepended: users = events.prefix(added).filter { $0.role == "user" }; launchUsers.insert(contentsOf: users, at: 0)
        case .revised: users = events.filter { $0.role == "user" }; launchUsers = users; latestLaunchUserDate = nil
        case .none: return
        }
        if let date = users.lazy.compactMap(\.date).max() {
            latestLaunchUserDate = max(latestLaunchUserDate ?? date, date)
        }
    }
    private func reconcileMessages() {
        guard let watermark = localMessages.lazy.filter({ !$0.dryRun && $0.stage < 4 })
            .map({ $0.originCursor ?? $0.watermark }).min() else { return }
        let launchCursors = Set(launchLinks.keys)
        let ordinaryEvents = history.events(after: watermark).filter {
            guard let cursor = $0.cursor else { return false } // Unpositioned rows are not cursor zero.
            return !launchCursors.contains(cursor)
        }
        for i in localMessages.indices where localMessages[i].stage < 4 {
            let before = localMessages[i].stage
            localMessages[i].reconcile(ordinaryEvents, working: thinking)
            if before < 2 && localMessages[i].stage >= 2 { failedDrafts.remove(localMessages[i].id) }
            if before < 4 && localMessages[i].stage == 4 { replyRevision += 1 }
            let message = localMessages[i]
            if !message.dryRun, message.originCursor != nil, let end = message.reachedAt[4],
               !recordedDurations.contains(message.id), end > message.createdAt {
                let start = message.createdAt
                recordedDurations.insert(message.id)
                durations = Array((durations + [end.timeIntervalSince(start)]).suffix(20))
                UserDefaults.standard.set(durations, forKey: historyKey)
            }
        }
    }
    // Only a transcript is worth keeping: the screen fallback is not a conversation.
    private func persist(force: Bool = false) {
        guard !dryRun, snapshot?.source == "transcript" else { return }
        let cursor = maximumCursor
        let changedIdentity = conversation != savedIdentity
        guard force || changedIdentity || cursor != savedCursor else { return }
        guard force || changedIdentity || Date().timeIntervalSince(lastSaved) >= 3 else { return }
        savedCursor = cursor; savedIdentity = conversation; lastSaved = .now
        var saved = snapshot
        saved?.agent = conversation.agent
        saved?.agentSessionId = conversation.sessionID
        saved?.agentProcess = conversation.process
        cache.save(events, snapshot: saved)
    }
    var canLoadOlder: Bool {
        ended == nil && mirrorAt == nil && !MirrorPolicy.shouldRead(mirrorState())
            && !needsFullSnapshot && !atStart && nextBefore != nil && !loading && !loadingOlder
    }
    /// The caller learns what became of its ask: the scroll owner decides from it
    /// whether a climb may go on (a page not asked for is not a failed page).
    @discardableResult func loadOlder() async -> TalkOlderOutcome {
        TalkTranscriptMetrics.historyRequested(self)
        guard canLoadOlder, let before = nextBefore else { return .notStarted }
        TalkTranscriptMetrics.historyStarted(self)
        let generation = conversationGeneration
        let revisionAtRequest = reloadRevision
        loadingOlder = true
        // An accepted pull belongs to the room, not the transient refresh view.
        // Rebuilding refreshable may cancel its caller while the page is in flight.
        let outcome = await Task {
            let outcome = await loadOlderPage(before: before, generation: generation, revision: revisionAtRequest)
            #if DEBUG
            defer { olderTaskWillReturn?(outcome) }
            #endif
            if outcome == .replaced {
                loadingOlder = false
                guard generation == conversationGeneration, mirrorAt == nil else { return outcome }
                await refresh(fullSnapshot: true)
                // The newest read can still be this room (the older read met a stand-in
                // screen): nothing moved, so say so instead of asking again in silence.
                if generation == conversationGeneration, mirrorAt == nil, nextBefore == before,
                   !atStart, olderError == nil { olderError = "古い履歴を読み込めませんでした。" }
            }
            return outcome
        }.value
        // Cleared where the caller resumes, so the scroll owner marks the landing in
        // the same main turn: whichever update lays the page out sees one of the two.
        // A replaced room cleared it before its read, and another page may since own it.
        if outcome != .replaced { loadingOlder = false }
        return outcome
    }
    private func loadOlderPage(before: String, generation: Int, revision: Int) async -> TalkOlderOutcome {
        var current: Bool {
            generation == conversationGeneration && revision == reloadRevision && mirrorAt == nil && nextBefore == before
        }
        guard current else { return .replaced }
        do {
            let value: TalkResponse = try await client.get("talk/\(sessionID)",
                query: [.init(name: "limit", value: "50"), .init(name: "before", value: before)])
            guard !Task.isCancelled else { TalkTranscriptMetrics.historyCancelled(self); return .failed }
            guard current else { return .replaced }
            let switchReason = change(to: value.conversation, reason: value.reason)
            let unverifiedAgy = snapshot?.agent == "agy" &&
                (value.agentSessionId == nil || value.source != "transcript" || value.agyIdentity != snapshot?.agyIdentity)
            if switchReason != nil || unverifiedAgy || (value.source != nil && value.source != "transcript") {
                requireFreshSnapshot(switchReason)
                return .replaced
            }
            // Reject a malformed page atomically. The button can retry the same
            // opaque token, including a continuation beyond Int.max. A server that
            // predates atStart marks the first page by its missing token alone.
            guard !value.head.missingBoundary else { throw ClientError.invalidResponse }
            conversation = conversation.learning(value.conversation)
            let known = events.count
            let change = history.add(value.events, older: true)
            arrivals.record(history, from: .existing, conversation: conversationGeneration)
            placeWork(change, previousCount: known)
            historyChanged(change, previousCount: known)
            liveHead = value.head
            olderError = nil; olderRevision += 1
            return .joined(added: events.count - known)
        } catch {
            guard current else { return .replaced }
            if Task.isCancelled { TalkTranscriptMetrics.historyCancelled(self) }
            else { olderError = error.localizedDescription }
            return .failed
        }
    }
    fileprivate struct Outgoing {
        let id: String
        let raw: String
        let draftEdits: Int
        let approved: TalkComposerScreen.Capture?
        let text: String
        let agyIdentity: TalkAgyIdentity?
        let answer: AnswerCheckTicket
        let target: KeyboardTarget
        let conversation: Int
        let room: TalkStore
    }

    @MainActor @Observable fileprivate final class Outbox {
        var pending: [Outgoing] = []
        var drainTask: Task<Void, Never>?

        func remove(where shouldRemove: (Outgoing) -> Bool) -> [Outgoing] {
            let removed = pending.filter(shouldRemove)
            if !removed.isEmpty { pending.removeAll(where: shouldRemove) }
            return removed
        }
    }

    @MainActor @Observable fileprivate final class AgyComposer {
        // A send keeps this state alive through its reply, even with no screen on the stack.
        static let active = NSMapTable<NSString, AgyComposer>.strongToWeakObjects()
        private let key: String?
        private(set) var draft: String
        private(set) var draftRevision = 0
        let outbox = Outbox()
        var notice: String?
        @ObservationIgnored weak var room: TalkStore?

        init(key: String?, draft: String) {
            self.key = key
            self.draft = draft
        }

        func save(_ value: String) {
            guard value != draft else { return }
            draft = value
            if let key { UserDefaults.standard.set(value, forKey: key) }
            draftRevision += 1
        }
    }

    private let localOutbox = Outbox()

    private func resetAgySelection(matching read: AnswerCheckTicket) {
        askEpoch += 1
        question = nil
        selectionRejected = false
        refusalKey = nil
        vimKey = nil
        resumedAnswerID = nil
        // A stale agent snapshot may invalidate its own view but must not
        // clear a newer operation or its draft in another view of the room.
        if read.version == answerRoom.version, answerRoom.current(read.operation),
           !asking || answerAttempt?.agyFingerprint != nil {
            discardFreeDraft()
            if let id = read.operation { answerRoom.replace(nil, matching: id) }
            answerAwaitingSelection = false
            answerNeedsPC = false
            answerNotice = nil
        }
        resetDialogConfirmation()
        clearConfirmation.reset()
        clearExpiry?.cancel()
    }

    private func moveToAgyIdentity(_ identity: TalkAgyIdentity?, matching read: AnswerCheckTicket) {
        resetAgySelection(matching: read)
        localMessages.removeAll { $0.agyIdentity != identity }
        reservations = []
        restoreQueuedDrafts(from: localOutbox, keeping: identity)
        if !draft.isEmpty { showAgyNotice(Copy.agyConversationChanged) }
    }

    private func restoreQueuedDrafts(from outbox: Outbox, keeping identity: TalkAgyIdentity?) {
        let refused = outbox.remove { $0.agyIdentity != identity }
        guard !refused.isEmpty else { return }
        for item in refused { item.room.rejectAgyBubble(item.id, notice: Copy.agyConversationChanged) }
        restoreAgyDraft(refused)
        for item in refused { item.room.failedDrafts.finishCheck(id: item.id, draftKey: item.room.draftKey) }
        showAgyNotice(Copy.agyConversationChanged)
    }

    private func restoreAgyDraft(_ refused: [Outgoing]) {
        guard !refused.isEmpty else { return }
        let drafts = refused.map(\.raw) + (draft.isEmpty ? [] : [draft])
        saveDraft(drafts.joined(separator: "\n"))
        localDraftRevision += 1
    }

    private func showAgyNotice(_ notice: String) {
        let room = agyComposer?.room ?? self
        if let agyComposer {
            agyComposer.notice = notice
            room.mutationError = nil
        } else {
            room.mutationError = notice
        }
        room.announce(notice)
        room.failureRevision += 1
    }

    private func recoverAgyConversation(notice: String = Copy.agyConversationChanged, afterConflict: Bool = false) {
        let room = agyComposer?.room ?? self
        if afterConflict { room.agyConflictNeedsOverview = true }
        room.requireFreshSnapshot()
        room.resetAgySelection(matching: answerCheckTicket)
        showAgyNotice(notice)
        room.scheduleRefresh()
    }

    private func recoverAgyRoute(revision: Int) async throws -> Bool {
        let overview: Overview = try await client.get("overview")
        guard !Task.isCancelled, revision == reloadRevision, ended == nil else { return true }
        guard let workspaces = overview.workspaces else { throw ClientError.invalidResponse }

        let panes = workspaces.flatMap { $0.panes ?? [] }
        let tab = panes.lazy.flatMap { $0.tabs ?? [] }.first { $0.terminalSessionId == sessionID }
        let pane = panes.first { $0.terminalSessionId == sessionID }
        let row = tab ?? pane
        let destination: Destination?
        if let row, row.agent == nil || row.agent == "none" {
            destination = .terminal(sessionID)
        } else {
            destination = tab.flatMap(Destination.tab) ?? pane.flatMap(Destination.pane)
        }
        // The terminal switched again while the first page was being read.
        // Its current PTY conversation can be loaded through the existing route.
        if destination == .talk(sessionID) { return false }
        if row == nil, workspaces.contains(where: { $0.error != nil }) { throw ClientError.invalidResponse }

        let notice: String
        if row == nil { notice = "PC でタブが閉じられました。" }
        else if destination == nil { notice = "PC のタブの行き先を確認できませんでした。" }
        else { notice = "PC で会話が切り替わりました。" }
        agyRecovery = AgyRecovery(notice: notice, destination: destination)
        ended = notice
        endedTitle = row?.title
        error = nil
        acceptConversation(TalkConversationIdentity(), replacing: true)
        snapshot = nil
        setEvents([], replacing: true, force: true)
        announce(notice)
        return true
    }

    private func isDisplayedAgyCurrent(_ displayed: TalkAgyIdentity?) -> Bool {
        guard let displayed, displayed != snapshot?.agyIdentity else { return true }
        recoverAgyConversation()
        return false
    }

    private func rejectAgyBubble(_ id: String, notice: String) {
        guard let index = localMessages.firstIndex(where: { $0.id == id }) else { return }
        localMessages[index].status = "sendFailed"
        localMessages[index].retryBlocked = true
        localMessages[index].reasonLine = notice
    }

    private func rejectAgySend(_ item: Outgoing, in outbox: Outbox, notice: String = Copy.agyConversationChanged,
                               afterConflict: Bool = false) {
        let refused = [item] + outbox.remove { $0.agyIdentity == item.agyIdentity }
        for item in refused { item.room.rejectAgyBubble(item.id, notice: notice) }
        restoreAgyDraft(refused)
        recoverAgyConversation(notice: notice, afterConflict: afterConflict)
    }

    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    /// Puts the message on screen and in the outbox at once, and returns when the
    /// outbox that took it is empty. The composer is free again as soon as the
    /// bubble is there; messages sent meanwhile go out one at a time, in order.
    // An approval belongs to the visible copy of this one draft. It never
    // enters saved state, notification replies or the launch queue.
    struct ScreenReview: Identifiable {
        let id = UUID()
        let messageID: String
        let text: String
        let edit: Int
        let target: KeyboardTarget
        let keys: Int
        let screen: TalkComposerScreen.Review

        var timeLabel: String {
            "iPhone で取得　" + screen.readAt.formatted(date: .abbreviated, time: .standard)
        }

        var preview: String {
            let frame = screen.capture.frame
            // Keep the input in view even on a tall pane with blank padding.
            let visible = frame.lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return visible.suffix(12).joined(separator: "\n")
        }
    }
    private var pendingReview: ScreenReview?
    var screenReview: ScreenReview? {
        guard let review = pendingReview, ownsScreen, canSubmit, !answerRoom.keyBusy,
              review.target == keyboardTarget, review.keys == answerRoom.keyRevision,
              draftEdits == review.edit, restoredDraftID == review.messageID, draft == review.text else { return nil }
        return review
    }

    func cancelScreenReview(_ id: UUID) {
        guard pendingReview?.id == id else { return }
        pendingReview = nil
    }

    func sendFromScreenReview(_ id: UUID) async {
        guard let review = screenReview, review.id == id, !sending, !interrupting, !pickerSending else { return }
        pendingReview = nil
        mutationError = nil
        await sendNormally(review.text, text: TalkSendText.normalize(review.text), retryID: review.messageID,
                           approved: review.screen.capture)
    }

    var editorRevision: Int { draftEdits }
    private var submittedDraft: (revision: Int, text: String)?
    func submit(_ raw: String, retryID: String? = nil, displayedAgy: TalkAgyIdentity? = nil,
                target: KeyboardTarget? = nil, edit: Int? = nil) async {
        guard isDisplayedAgyCurrent(displayedAgy), target == nil || target == keyboardTarget,
              edit == nil || edit == draftEdits else { return }
        if retryID == nil, (snapshot?.agyIdentity == nil || edit != nil || sending || !draft.isEmpty), let submittedDraft, submittedDraft.revision == draftEdits,
           submittedDraft.text == raw { return }
        if questionOpen {
            if answerInputHint != nil { stoppedForAnswer = answerAttempt?.id }
            else { mutationError = selectionNotice }
            return
        }
        if let pendingInputNotice {
            mutationError = pendingInputNotice
            announce(pendingInputNotice)
            return
        }
        guard canSubmit else {
            if queuesLaunchMessage, let notice = launch?.retentionNotice {
                mutationError = notice
                announce(notice)
            }
            return
        }
        let text = TalkSendText.normalize(raw)
        guard TalkSendText.valid(text) else { mutationError = TalkWriteError.invalidMessage.localizedDescription; return }
        if let entry = slash.entry(for: text) { slash.remember(entry) }
        if !clearConfirmation.permits(text, agent: snapshot?.agent ?? launch?.record.request.target) {
            clearExpiry?.cancel()
            clearExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self else { return }
                self.clearConfirmation.reset()
                self.localDraftRevision += 1
            }
            localDraftRevision += 1
            return
        }
        clearExpiry?.cancel()
        mutationError = nil
        if let launch, queuesLaunchMessage, retryID == nil {
            let clear = draft == raw || draft == text
            guard launch.enqueue(text, afterCursor: history.maximumCursor ?? -1, clearingDraft: clear) else {
                mutationError = launch.retentionNotice ?? "未送信のメッセージを追加できませんでした。入力欄に残しています。"
                return
            }
            if clear { saveDraft(""); localDraftRevision += 1 }
            submittedDraft = (draftEdits, raw)
            revision += 1
            return
        }
        if let launch = boundLaunch, snapshot?.agent != "agy",
           launch.waitsToSendInOrder || launch.preparingDiscard {
            guard retryID == nil, launch.enqueueFollowUp(text, target: snapshot?.terminalTarget, conversation: snapshot?.conversation) else {
                mutationError = "送信待ちに追加できませんでした。入力欄に残しています。"
                return
            }
            pendingTap = nil
            clearSentDraft(raw, text: text)
            submittedDraft = (draftEdits, raw)
            revision += 1
            return
        }
        await sendNormally(raw, text: text, retryID: retryID)
    }

    /// A new draft, including one typed and then erased, belongs to the next send.
    /// A missing receipt must never put the previous send back under the send button.
    private func recoverDraft(_ item: Outgoing, unconfirmed: Bool) {
        if !unconfirmed, !leftRoom, draft.isEmpty, draftEdits == item.draftEdits,
           !failedDrafts.editorChanged(during: item.id),
           item.agyIdentity == snapshot?.agyIdentity, agyComposer == nil || agyComposer?.room === self {
            saveDraft(item.raw)
            restoredDraftID = item.id
            localDraftRevision += 1
            failedDrafts.remove(item.id)
        } else {
            failedDrafts.keep(id: item.id, text: item.raw, unconfirmed: unconfirmed)
        }
    }

    private func clearSentDraft(_ raw: String, text: String) {
        if draft == raw || draft == text { saveDraft(""); localDraftRevision += 1 }
    }

    private func sendNormally(_ raw: String, text: String, retryID: String? = nil,
                              approved: TalkComposerScreen.Capture? = nil) async {
        pendingReview = nil
        let agyIdentity = snapshot?.agyIdentity
        let outbox = agyIdentity == nil ? localOutbox : (agyComposer?.outbox ?? localOutbox)
        let id: String
        if let retryID {
            guard let index = localMessages.firstIndex(where: { $0.id == retryID }),
                  approved == nil ? localMessages[index].retryAllowed :
                    (restoredDraftID == retryID && !localMessages[index].dispatched && localMessages[index].status == "sendFailed"),
                  localMessages[index].agyIdentity == agyIdentity else { return }
            guard localMessages[index].terminalTarget == snapshot?.terminalTarget,
                  localMessages[index].terminalSession == snapshot?.terminalSessionId,
                  localMessages[index].destination == snapshot?.conversation else {
                mutationError = TalkComposerScreen.PromptIssue.target.explanation
                return
            }
            id = retryID; localMessages[index].status = "sending"
            localMessages[index].dispatched = false
            // The bubble keeps its identity. The new attempt owns no old PC receipt.
            if let old = localMessages[index].reservationID { retriedReservations.insert(old) }
            localMessages[index].reservationID = nil
            localMessages[index].waitReason = nil
            localMessages[index].confirming = false
            localMessages[index].createdAt = .now
            localMessages[index].ambiguous = false; localMessages[index].conflicted = false
            localMessages[index].reasonLine = nil; localMessages[index].retryBlocked = false
        } else {
            var value = TalkLocalMessage(text: text, watermark: history.maximumCursor ?? -1,
                                         dryRun: dryRun, agyIdentity: agyIdentity)
            value.dispatched = false
            value.terminalTarget = snapshot?.terminalTarget
            value.terminalSession = snapshot?.terminalSessionId
            value.destination = snapshot?.conversation
            id = value.id; localMessages.append(value)
            markEcho(id)
        }
        let clearsEditor = retryID == nil ? (draft == raw || draft == text)
            : (restoredDraftID == id && TalkSendText.normalize(draft) == text)
        if clearsEditor {
            if agyIdentity == nil && !dryRun { failedDrafts.beginCheck(id: id, text: draft) }
            saveDraft(""); localDraftRevision += 1
        }
        if retryID == nil || approved != nil { submittedDraft = (draftEdits, raw) }
        revision += 1
        if agyIdentity != nil { agyComposer?.notice = nil }
        outbox.pending.append(Outgoing(id: id, raw: raw, draftEdits: draftEdits, approved: approved, text: text,
                                       agyIdentity: agyIdentity, answer: answerCheckTicket, target: keyboardTarget,
                                       conversation: conversationGeneration, room: self))
        // Nothing holds the composer from here on.
        if let tap = sendTaps[id] { PocketMetrics.record("send_unlock", ms: PocketMetrics.ms(since: tap), session: sessionID) }
        if outbox.drainTask == nil { outbox.drainTask = Task { await Self.drain(outbox) } }
        await outbox.drainTask?.value
    }
    private static func drain(_ outbox: Outbox) async {
        defer { outbox.drainTask = nil }
        while !outbox.pending.isEmpty {
            let next = outbox.pending.removeFirst()
            await next.room.post(next, in: outbox)
        }
    }
    private func keepUnsent(_ item: Outgoing, issue: TalkComposerScreen.PromptIssue) {
        let message = Copy.notDispatched + issue.explanation
        if let i = localMessages.firstIndex(where: { $0.id == item.id }) {
            localMessages[i].dispatched = false
            localMessages[i].status = "sendFailed"
            localMessages[i].ambiguous = false
            localMessages[i].reasonLine = message
            localMessages[i].retryBlocked = true
        }
        recoverDraft(item, unconfirmed: false)
        mutationError = message
        if case .review(let screen) = issue, restoredDraftID == item.id, draft == item.raw,
           keyboardTarget == item.target, canSubmit, ownsScreen, !answerRoom.keyBusy {
            let review = ScreenReview(messageID: item.id, text: draft, edit: draftEdits, target: item.target,
                                      keys: answerRoom.keyRevision, screen: screen)
            pendingReview = review
            announce(screen.reason + " " + review.timeLabel)
            return
        }
        failureRevision += 1
        announce(message)
    }

    private func post(_ item: Outgoing, in outbox: Outbox) async {
        let id = item.id, text = item.text
        // A refused preflight first restores or saves a separate copy.
        defer { failedDrafts.finishCheck(id: id, draftKey: draftKey) }
        let isAntigravity = item.agyIdentity != nil
        let openRoom = agyComposer?.room
        let current = isAntigravity && openRoom?.snapshot != nil ? (openRoom ?? self) : self
        if item.agyIdentity != current.snapshot?.agyIdentity || (isAntigravity && !current.agyWriteAllowed) {
            rejectAgySend(item, in: outbox)
            return
        }
        if current.questionOpen || current.pendingInputNotice != nil || current.answerRoom.checking {
            if !isAntigravity && !current.questionOpen { keepUnsent(item, issue: .record); return }
            let reason = current.selectionNotice
            if let index = localMessages.firstIndex(where: { $0.id == id }) {
                localMessages[index].status = "sendFailed"
                localMessages[index].ambiguous = false
                localMessages[index].reasonLine = reason
                localMessages[index].retryBlocked = true
            }
            recoverDraft(item, unconfirmed: false)
            if isAntigravity {
                showAgyNotice(reason)
            } else {
                failureRevision += 1
                mutationError = reason
                announce(reason)
            }
            return
        }
        do {
            let response: TalkMutationResult
            let deadline = TalkReadDeadline.write()
            do {
                let usesTerminalID = Destination.talkUsesTerminalID(current.snapshot?.agent)
                let terminalID = usesTerminalID ? item.target.terminal : nil
                if usesTerminalID && terminalID == nil { throw TalkWriteError.forbidden }
                current.composerIssue = nil
                // The bubble's UUID stays the same through the outbox and a manual retry.
                response = try await mutations.perform(
                    .send(item.raw, idempotencyKey: isAntigravity ? id : nil),
                    terminalSessionID: terminalID, agyIdentity: item.agyIdentity, terminalTarget: item.target.pin, deadline: isAntigravity ? nil : deadline,
                    beforeSend: {
                        if !isAntigravity {
                            guard current.ownsScreen, !current.questionOpen, current.pendingInputNotice == nil,
                                  !current.answerRoom.checking, !current.answerRoom.keyBusy, current.terminalNotice == nil,
                                  current.keyboardTarget == item.target else {
                                current.composerIssue = current.keyboardTarget == item.target ? .changed : .target
                                return false
                            }
                            // A token refusal after one explicit POST consumes the
                            // choice too. Never repeat it during automatic renewal.
                            // A review approved while a question was open is still
                            // single-use after the question closes; it then sends
                            // like any other message.
                            if item.approved != nil {
                                guard item.draftEdits == current.draftEdits,
                                      current.localMessages.first(where: { $0.id == id })?.dispatched == false else {
                                    current.composerIssue = .changed
                                    return false
                                }
                            }
                            if current.needsComposerCheck {
                                let proof = TalkSelectionRead(current.answerRoom)
                                guard let value = await current.freshComposer(item.answer, proof: proof, returning: false,
                                                                            deadline: deadline.pass, approved: item.approved),
                                      proof.current else { return false }
                                guard value.permitsOrdinaryInput else { current.applySelection(value); return false }
                            }
                            guard deadline.live, current.keyboardTarget == item.target, current.ownsScreen,
                                  item.approved == nil || item.draftEdits == current.draftEdits,
                                  current.canSubmit, !current.answerRoom.keyBusy else { return false }
                        }
                        // Once the request may be sent, never restore its
                        // text on relaunch as if it were still unsent.
                        self.failedDrafts.finishCheck(id: id, draftKey: self.draftKey)
                        if let index = self.localMessages.firstIndex(where: { $0.id == id }) {
                            self.localMessages[index].watermark = self.history.maximumCursor ?? -1
                            self.localMessages[index].dispatched = true
                        }
                        return true
                    })
            } catch TalkMutationClient.WritePaused.beforeRequest {
                keepUnsent(item, issue: current.composerIssue ?? (deadline.live ? .connection : .expired))
                return
            } catch TalkWriteError.serverResponse(409, "targetChanged", _, _) {
                rejectTerminalTarget()
                keepUnsent(item, issue: .target)
                return
            } catch {
                let metricCode: String?
                if case TalkWriteError.serverResponse(_, let serverError, _, let code) = error {
                    metricCode = code ?? serverError
                } else { metricCode = nil }
                markResponse(id, ok: false, result: "error", code: metricCode)
                throw error
            }
            markResponse(id, ok: true, result: response.result ?? "error",
                         code: response.result == "reserved" ? response.reason : response.code)
            let index = localMessages.firstIndex(where: { $0.id == id })
            // A new conversation can remove the bubble before the send has a result.
            if response.result == "failed", isAntigravity || index != nil {
                throw TalkWriteError.deliveryUnconfirmed(response.code ?? (isAntigravity ? response.reason : nil))
            }
            guard let i = index else {
                if isAntigravity { agyComposer?.room?.scheduleRefresh() }
                return
            }
            if response.result == "delivered" {
                localMessages[i].status = "delivered"; localMessages[i].advance(2)
                // A busy seat took it (2026-09-16 server); no `seat` at all is an
                // older server, and reads as before.
                localMessages[i].seatWorking = response.seat == "working"
                deliveryRevision += 1
                prompts.record(text)
            } else if response.result == "reserved", let reservation = response.id {
                localMessages[i].status = "reserved"; localMessages[i].reservationID = reservation
                // Still 送信中 on the phone; the reason is only said if the wait goes on.
                localMessages[i].waitReason = response.reason
                localMessages[i].confirming = response.reason == "confirming"
                localMessages[i].reasonLine = nil
                deliveryRevision += 1
                prompts.record(text)
                if response.dryRun == true {
                    reservations.append(.init(id: reservation, text: text, status: "pending",
                                              createdAt: nil, reserveReason: response.reason))
                }
            } else { throw TalkWriteError.uncertain }
            failedDrafts.remove(id)
            if response.opened != nil {
                selectionRejected = true
                reportSelectionResult(TalkSelectCopy.openedOnPC)
                await refreshSelection(preservingResult: true)
            } else if slash.entry(for: item.raw)?.category == .picker {
                await refreshSelection()
            }
            logger.info("native_send_finished dry=\(self.dryRun) result=\(response.result ?? "", privacy: .public)")
        } catch {
            if isAntigravity {
                if TalkAgyIdentity.wasRejected(error) {
                    rejectAgySend(item, in: outbox, afterConflict: true)
                    return
                }
                if case TalkWriteError.serverResponse(409, "agyOperationChanged", _, _) = error {
                    rejectAgySend(item, in: outbox, notice: Copy.agyOperationChanged)
                    return
                }
            }
            if let i = localMessages.firstIndex(where: { $0.id == id }) {
                if localMessages[i].originCursor != nil { return }
                localMessages[i].status = "sendFailed"
                localMessages[i].ambiguous = TalkFailure.ambiguous(error)
                if !localMessages[i].ambiguous { localMessages[i].dispatched = false }
                if case TalkWriteError.deliveryUnconfirmed(let code) = error {
                    localMessages[i].reasonLine = Copy.sendUnconfirmedReason(code)
                    localMessages[i].retryBlocked = true
                } else if case TalkWriteError.serverResponse(let status, let serverError, _, let code) = error {
                    if status == 409 && serverError == "selectionOpen" {
                        selectionRejected = true
                        localMessages[i].reasonLine = TalkSelectCopy.selectionFirst
                        localMessages[i].retryBlocked = true
                        mutationError = TalkSelectCopy.selectionFirst
                    } else {
                        let refusal = isAntigravity ? Copy.agySendRefusal(serverError) : nil
                        localMessages[i].reasonLine = refusal ?? Copy.sendHTTPReason(status: status, error: serverError, code: code)
                        localMessages[i].retryBlocked = status == 404 && serverError == "sessionNotAllowed"
                    }
                }
            }
            let reason = localMessages.first(where: { $0.id == id })?.reasonLine
            recoverDraft(item, unconfirmed: TalkFailure.ambiguous(error))
            if isAntigravity {
                if case TalkWriteError.deliveryUnconfirmed = error {
                    showAgyNotice(Copy.agyDeliveryUnconfirmed)
                } else {
                    showAgyNotice(reason ?? error.localizedDescription)
                }
            } else {
                failureRevision += 1
                mutationError = selectionRejected ? TalkSelectCopy.selectionFirst : reason == nil ? error.localizedDescription : nil
            }
        }
        // A GET can still disambiguate a timed-out send, without retrying its
        // POST; it runs behind the composer instead of in front of it.
        (isAntigravity ? (agyComposer?.room ?? self) : self).scheduleRefresh()
    }
    private func scheduleRefresh() {
        guard refreshTask == nil else { refreshAgain = true; return }
        refreshTask = Task {
            repeat {
                refreshAgain = false
                // A refresh already under way would make this one a no-op.
                while loading || loadingOlder { guard await pause(0.05) else { break } }
                await refresh()
            } while refreshAgain && !Task.isCancelled
            refreshTask = nil
        }
    }
    /// For tests: returns once queued sends and the refreshes behind them are done.
    func settle() async {
        while let task = localOutbox.drainTask ?? agyComposer?.outbox.drainTask
                ?? refreshTask ?? agyComposer?.room?.refreshTask {
            await task.value
        }
    }
    private func markResponse(_ id: String, ok: Bool, result: String, code: String? = nil) {
        guard let tap = sendTaps[id] else { return }
        var extra: [String: PocketMetrics.Value] = ["ok": .flag(ok), "result": .text(result)]
        if let code, !code.isEmpty { extra["code"] = .text(code) }
        PocketMetrics.record("send_response", ms: PocketMetrics.ms(since: tap), session: sessionID, extra: extra)
    }
    private func reconcileReservations(listed: [TalkReservation]) {
        // Stopped on the web or another phone: the bubble must not spin on. (A send
        // missing from the list is left alone: a Codex seat lists under another id.)
        for i in localMessages.indices where localMessages[i].status == "reserved" && !localMessages[i].dryRun {
            guard let id = localMessages[i].reservationID,
                  listed.contains(where: { $0.id == id && $0.status == "canceled" }) else { continue }
            localMessages[i].status = "canceled"; localMessages[i].reasonLine = nil
        }
        for i in localMessages.indices where localMessages[i].status == "reserved" {
            guard let id = localMessages[i].reservationID, let r = reservations.first(where: { $0.id == id }) else { continue }
            if r.status == "delivered" && localMessages[i].stage < 2 {
                localMessages[i].status = "delivered"; localMessages[i].reasonLine = nil
                localMessages[i].advance(2); deliveryRevision += 1
            } else if r.status == "delivering" {
                localMessages[i].confirming = true
            } else if r.status == "pending" {
                // A stale write can return to pending before the PC writes any bytes.
                // A receipt for an already written send must never become stoppable.
                let written = r.reserveReason == "confirming" || localMessages[i].waitReason == "confirming"
                localMessages[i].confirming = written
                localMessages[i].waitReason = written ? "confirming" : r.reserveReason
            } else if r.status == "failed" {
                localMessages[i].status = "sendFailed"
                // Only a send the PC proved it never took may be sent again with one tap.
                localMessages[i].ambiguous = false; localMessages[i].retryBlocked = r.reason != "notDelivered"
                localMessages[i].reasonLine = Copy.reservationFailureReason(r.reason)
            } else if r.status == "expired" {
                localMessages[i].status = "expired"; localMessages[i].reasonLine = nil
            }
        }
    }
    func cancelReservation(_ id: String) async {
        if let launch, launch.messages.contains(where: { $0.id == id }) {
            await launch.cancelReservation(id)
            return
        }
        // A bubble's own reservation can be stopped before the next list read arrives.
        guard !canceling.contains(id),
              !localMessages.contains(where: { $0.reservationID == id && $0.confirming }),
              reservations.contains(where: { $0.id == id && $0.status == "pending" && $0.reserveReason != "confirming" })
                || localMessages.contains(where: { $0.reservationID == id && $0.canStop }) else { return }
        canceling.insert(id); defer { canceling.remove(id) }
        do {
            let response = try await mutations.perform(.cancel(id))
            guard response.result == "canceled" else { throw TalkWriteError.uncertain }
            reservations.removeAll { $0.id == id }
            localMessages.removeAll { $0.reservationID == id }
            mutationError = nil
        } catch { mutationError = error.localizedDescription; failureRevision += 1 }
    }
    func answer(_ answer: TalkAskAnswer, fingerprint: String, displayedAgy: TalkAgyIdentity? = nil) async {
        guard ownsScreen, isDisplayedAgyCurrent(displayedAgy), canAnswer, let current = question,
              current.fingerprint == fingerprint, let ask = current.ask else { return }
        let agyIdentity = snapshot?.agyIdentity
        let freeTextAllowed = ask.offersFreeText(serverAllows: current.freeTextAllowed)
        if case .text(let typed) = answer {
            // The card does not offer this; a typed answer to anything else is not sent.
            guard freeTextAllowed else { return }
            let check = TalkAskFreeText.check(typed)
            guard check.text != nil else {
                if let reason = check.reason { answerNotice = reason }
                return
            }
        }
        let requestID = agyIdentity == nil ? current.answerRequestID : nil
        let operation = TalkAnswerAttempt(questionKey: TalkAnswerCopy.questionKey(ask),
                                          agyFingerprint: agyIdentity == nil ? nil : fingerprint,
                                          requestID: requestID, step: requestID == nil ? nil : TalkAnswerAttempt.step(of: ask),
                                          originalFingerprint: fingerprint)
        let room = answerRoom
        guard !leftRoom, room.begin(operation) else { return }
        defer { room.finish(operation.id) }
        askEpoch += 1
        let epoch = askEpoch
        firstReceiptCheck = answerScreenActive
        resumedAnswerID = nil
        refusalKey = nil
        func currentPost() -> Bool {
            answerRoom === room && room.posting == operation.id && room.current(operation.id)
        }
        do {
            let response = try await mutations.perform(.ask(ask, fingerprint, answer, freeTextAllowed: freeTextAllowed),
                                                       agyIdentity: agyIdentity, beforeSend: {
                room.posting == operation.id && room.current(operation.id)
            })
            guard currentPost() else { return }
            guard agyIdentity == nil || (epoch == askEpoch && agyWriteAllowed) else {
                room.finish(operation.id)
                await refreshSelection()
                return
            }
            guard ["delivered", "advanced"].contains(response.result) else { throw TalkWriteError.uncertain }
            let delivered = response.result == "delivered"
            if delivered, var attempt = answerAttempt {
                if response.confirmsAnswer(requestID) || (mutations.dryRun && response.dryRun == true && requestID == nil) {
                    recordDelivery(attempt)
                } else {
                    // v4 can identify the question but returns only a result.
                    // A submitted answer has no receipt or success feedback yet.
                    attempt.sentWithoutReceipt = true
                    discardFreeDraft()
                    attempt.message = TalkAnswerCopy.submittedWaiting
                    answerRoom.preventRepost(attempt)
                    setAnswerAttempt(attempt)
                    answerNotice = attempt.message
                }
            } else if var attempt = answerAttempt {
                guard (response.requestId == nil && response.deliveryState == nil)
                    || (response.requestId == requestID && requestID != nil && response.deliveryState == "advanced")
                else { throw TalkWriteError.uncertain }
                attempt.outcome = .advanced
                attempt.message = TalkAnswerCopy.advancing
                setAnswerAttempt(attempt)
                answerNotice = attempt.message
                discardFreeDraft()
            }
            if mutations.dryRun && delivered && (response.dryRun == true || requestID == nil) {
                setAnswerAttempt(nil)
                answerAwaitingSelection = false
                if let picker = current.picker {
                    applySelection(TalkAskResponse(available: current.available, fingerprint: nil, ask: nil, picker: picker))
                } else { question = nil }
                answerNotice = "DRY: 回答送信の表示を確認しました。PCには送っていません。"
            }
        } catch where agyIdentity != nil && TalkAgyIdentity.wasRejected(error) {
            guard currentPost() else { return }
            room.finish(operation.id)
            recoverAgyConversation(afterConflict: true)
            return
        } catch TalkWriteError.response(409, "keyNotConfirmed") where agyIdentity != nil {
            guard currentPost() else { return }
            room.finish(operation.id)
            answerChecking = true
            defer { answerChecking = false }
            let notice = Copy.answerKeyUnconfirmed
            let attemptID = answerAttempt?.id
            if var attempt = answerAttempt {
                attempt.message = notice
                setAnswerAttempt(attempt)
            }
            answerNotice = notice
            announce(notice)
            failureRevision += 1
            requireFreshSnapshot()
            scheduleRefresh()
            await refreshTask?.value
            if let attemptID, answerAttempt?.id == attemptID { answerNotice = notice }
            return
        } catch TalkWriteError.response(_, let code) where TalkAskFreeCopy.refusal(code) != nil {
            guard currentPost() else { return }
            // The server said no before any text reached the PC (too long for its screen, vim in
            // normal mode, characters it cannot take; with vim the number key was already sent):
            // the card stays open with its text, to be fixed and sent again, so the question
            // is not held back for a reread.
            setAnswerAttempt(nil)
            answerAwaitingSelection = false
            answerNotice = TalkAskFreeCopy.refusal(code)
            refusalKey = TalkAnswerCopy.questionKey(ask)
            if code == "askFreeTextVim" { vimKey = refusalKey }
            failureRevision += 1
        } catch {
            if let answerSteps, TalkLaunch.argument("-PocketStubAskFree") == "slowPost" {
                revision += 1
                await answerSteps.pause("finishPost")
            }
            guard currentPost() else { return }
            let failure = TalkAnswerCopy.failure(error)
            if var attempt = answerAttempt {
                attempt.outcome = failure.permitsRetryAfterRead ? .rejected : .unconfirmed
                attempt.permitsRetryAfterRead = failure.permitsRetryAfterRead
                attempt.message = failure.message
                if case TalkWriteError.response(409, let code) = error,
                   code == "conversationUnavailable" || code == "stateUnavailable" {
                    attempt.refusedFingerprint = fingerprint
                    answerNeedsPC = true
                }
                if case TalkWriteError.response(502, "askNotDelivered") = error, attempt.requestID != nil {
                    attempt.checksReceipt = true
                    attempt.receiptDeadline = Date().addingTimeInterval(30)
                    attempt.message = TalkAnswerCopy.unconfirmed
                }
                setAnswerAttempt(attempt)
            }
            answerNotice = answerAttempt?.message ?? failure.message
            failureRevision += 1
        }
        room.finish(operation.id)
        if waitingForReceipt {
            room.visible?.startReceiptCheck()
        } else if !mutations.dryRun || (requestID != nil && (TalkSelectStubFixture.active || answerAttempt?.outcome == .rejected)) {
            // The initiating view may already have been replaced.
            if let target = room.visible ?? (leftRoom ? nil : self) { await target.recheckAnswer() }
        }
    }
    func recheckAnswer() async {
        guard !leftRoom, !asking, !answerRoom.checking, !answerRoom.keyBusy, ended == nil else { return }
        if !waitingForReceipt && !canReadSelection { deferredSelection = true; return }
        if waitingForReceipt {
            guard !leftRoom else { return }
            firstReceiptCheck = false
            startReceiptCheck()
            await receiptTask?.value
            return
        }
        let generation = answerGeneration
        answerChecking = true
        defer { if generation == answerGeneration { answerChecking = false } }
        let room = answerRoom, operation = answerAttempt?.id, version = answerRoom.version
        let deadline = TalkReadDeadline()
        await refreshSelection(within: deadline)
        guard generation == answerGeneration, canReadSelection, deadline.live else { return }
        // A discarded GET must not copy an earlier error or request a
        // transcript on behalf of a later operation from another view.
        guard !Task.isCancelled, !leftRoom, !asking, room === answerRoom,
              operation != nil || version == room.version, room.current(operation) else { return }
        if ancillaryErrors["ask"] != nil {
            answerNotice = TalkAnswerCopy.readFailed
        }
        if let attempt = answerAttempt, attempt.outcome == .delivered {
            do {
                guard try await refreshSnapshot(full: needsFullSnapshot, answerCheck: answerCheckTicket, checkDeadline: deadline),
                      deadline.live, room === answerRoom, room.current(attempt.id) else { return }
                updateAnswerResumeNotice()
            } catch {
                if !Task.isCancelled, generation == answerGeneration, canReadSelection,
                   room === answerRoom, room.current(attempt.id) {
                    answerNotice = "回答は送信済みですが、作業の再開を確認できません。もう一度確かめてください。"
                }
            }
        }
    }
    func attachVideo(_ selection: VideoSelection) async {
        guard canAttach, !sending else { return }
        let client = VideoUploadClient(base: base, session: mutations.session, dryRun: mutations.dryRun)
        if let record = await videos.attach(selection, client: client) {
            saveDraft(TalkAttachmentLines.adding(record.path, to: draft))
            localDraftRevision += 1
        }
    }
    func removeVideo(_ id: UUID) {
        guard let path = videos.remove(id) else { return }
        saveDraft(TalkAttachmentLines.removing(path, from: draft))
        localDraftRevision += 1
    }
    func attach(_ data: Data) async {
        guard canAttach else { return }
        attaching = true; defer { attaching = false }
        do {
            let response = try await mutations.perform(.upload(data, snapshot?.agent ?? "claude"))
            guard let path = response.path, !path.isEmpty else { throw TalkWriteError.uncertain }
            // The row first: saveDraft would otherwise take the new path line
            // for one brought back with a saved draft and add a second row.
            attachments.append(Attachment(id: UUID().uuidString, path: path, thumbnail: TalkAttachment.thumbnail(data), image: data))
            attachmentRevision += 1
            saveDraft(TalkAttachmentLines.adding(path, to: draft))
            localDraftRevision += 1; mutationError = nil
        } catch { mutationError = error.localizedDescription; failureRevision += 1 }
    }
    /// The picked photo was still over the upload limit after reduction; nothing was sent.
    func attachmentRejected() {
        mutationError = "写真が大きすぎて送れません（縮小後 4 MB まで）。"; failureRevision += 1
    }
}
private func result<T: Sendable>(_ body: @Sendable () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}
/// What became of one ask for an older page.
enum TalkOlderOutcome: Equatable, Sendable {
    /// Nothing was asked: a refresh or another page held the room, or nothing is left.
    case notStarted
    /// The page came back and was joined; `added` counts the events new to the room.
    case joined(added: Int)
    /// The request failed or was cancelled; the cursor stays where it was.
    case failed
    /// The page belongs to another conversation, so the room is read again from the newest.
    case replaced
}
// When the list was tapped, so the room can say how long it took to exist.
enum TalkOpen {
    nonisolated(unsafe) private static var tappedAt: PocketMetrics.Instant?
    static func tapped(at time: PocketMetrics.Instant = PocketMetrics.now) { tappedAt = time }
    static func take() -> PocketMetrics.Instant? {
        let value = tappedAt
        tappedAt = nil
        return value
    }
}
enum TalkLaunch {
    // The arguments are fixed for the process. SwiftUI reads these flags
    // repeatedly while laying out a room, so do not bridge argv on every read.
    private static let args = ProcessInfo.processInfo.arguments
    static func argument(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }
    static func evidenceFlag(_ name: String) -> Bool { dryRun && argument(name) == "YES" }
    static var dryOutcome: String { dryRun ? argument("-PocketDryOutcome") ?? "delivered" : "delivered" }
    static var evidenceAppearance: ColorScheme? {
        guard dryRun else { return nil }
        return argument("-PocketEvidenceAppearance") == "dark" ? .dark : argument("-PocketEvidenceAppearance") == "light" ? .light : nil
    }
    static func isDryRun(arguments: [String]) -> Bool {
        guard let i = arguments.firstIndex(of: "-PocketDryRunWrites"), arguments.indices.contains(i + 1) else { return false }
        return arguments[i + 1] == "YES"
    }
    static let dryRun = isDryRun(arguments: args)
    // Measurement markers, separate from DRY: the cache is deliberately off in
    // DRY, so how a room opens can only be measured on a real read.
    static let measuring = argument("-PocketMeasure") == "YES"
    // A measurement of rooms opened with nothing saved: the cache is not read and
    // nothing is warmed ahead. Only honoured while measuring.
    static var measureWithoutCache: Bool { measuring && argument("-PocketMeasureNoCache") == "YES" }
}
