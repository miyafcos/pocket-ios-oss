import Foundation

/// One launch keeps the same identity while its destination becomes known.
@MainActor @Observable
final class LaunchTalk: Identifiable {
    enum Phase: Equatable { case creating, booting, ready, failed(String) }

    struct Message: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let text: String
        let createdAt: Date
        let afterCursor: Int
        var attempted = false
        var receipt: TalkReservation?
        var registrationStopped = false

        var unresolved: Bool {
            receipt == nil || receipt?.status == "pending" || receipt?.status == "delivering"
        }
        var delivered: Bool { receipt?.status == "delivered" }
        var canCancel: Bool { receipt?.status == "pending" || (attempted && receipt == nil) }
        var mayStillArrive: Bool { unresolved && (attempted || receipt != nil) }
        var definitelyUnsent: Bool {
            switch receipt?.status {
            case "canceled", "expired": return true
            case "failed":
                return ["reservationLimit", "launchReservationTargetGone", "target gone",
                        "registrationRefused", "reservationRouteUnavailable", "notRegistered",
                        "localQueueExpired"].contains(receipt?.reason ?? "")
            default: return false
            }
        }

        func deliveryLabel(connected: Bool) -> String {
            switch receipt?.status {
            // 2026-12-11: one word while it is on its way, whatever the PC waits for.
            case "pending", "delivering": return "送信中"
            case "delivered": return "送信済み"
            case "expired": return Copy.sendExpired
            case "canceled": return "送信をやめました"
            case "failed":
                switch receipt?.reason {
                case "reservationLimit": return "送信待ちがいっぱいのため送れませんでした"
                case "launchReservationTargetGone", "target gone": return "PC のタブが見つからず送れませんでした"
                case "registrationRefused": return "PC が受け付けず送れませんでした"
                case "reservationRouteUnavailable": return "接続先が受け付けず送れませんでした"
                case "notRegistered": return "PC に登録されていません"
                case "localQueueExpired": return "保存期限が過ぎたため、PC に送っていません"
                default: return "送信を確認できませんでした"
                }
            default: return attempted ? "送信中" : "未送信（この iPhone に保存済み）"
            }
        }
    }

    struct FollowUp: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let text: String
        let createdAt: Date
        var attempted = false
        var refusal: String?
        var terminalTarget: TalkTerminalTarget?
        var conversation: TalkConversationIdentity?

        var deliveryUnconfirmed: Bool { attempted && refusal == nil }
    }

    struct DiscardSummary: Equatable {
        let unsent: Int
        let reservationsThatMayArrive: Int
        let followUpsInDoubt: Int
        let tabMayOpen: Bool
        let canceledReservations: Bool

        var needsConfirmation: Bool { reservationsThatMayArrive > 0 || followUpsInDoubt > 0 || tabMayOpen }

        var confirmation: String {
            var lines: [String] = []
            if unsent > 0 { lines.append("送っていない文 \(unsent) 件も消えます。") }
            if reservationsThatMayArrive > 0 {
                lines.append("送信中の文 \(reservationsThatMayArrive) 件は PC で届くことがあります。")
            }
            if followUpsInDoubt > 0 {
                lines.append("送信を確認できていない文 \(followUpsInDoubt) 件は PC で届くことがあります。")
            }
            if tabMayOpen { lines.append("PC にタブが作られることがあります。") }
            if canceledReservations {
                lines.append("PC で止めた送信は、「戻る」を押しても元には戻りません。")
            }
            return lines.joined(separator: "\n")
        }
    }

    struct Record: Codable, Equatable, Sendable {
        let id: UUID
        let base: String
        let request: LaunchRequest
        let acceptsSpec: Bool
        var startedAt: Date = .now
        var result: LaunchResult?
        var sessionID: String?
        var failure: String?
        var draft = ""
        var draftRevision = 0
        var messages: [Message] = []
        var followUps: [FollowUp] = []

        var needsRecovery: Bool { !draft.isEmpty || messages.contains { !$0.delivered } || !followUps.isEmpty }
        var needsSlot: Bool { needsRecovery || (sessionID == nil && failure == nil) }
    }

    let id: UUID
    private(set) var record: Record
    private(set) var slow = false
    private(set) var storageError = false
    private(set) var receiptDelayed = false
    private(set) var canceling: Set<String> = []
    private(set) var cancellationErrors: [String: String] = [:]
    private let client: LaunchClient
    private let archive: LaunchTalkArchive
    private var recent: RecentSeats?
    private let uptime: @MainActor () -> TimeInterval
    private let wait: @MainActor (TimeInterval) async throws -> Void
    private var foregroundSince: TimeInterval?
    private var launchTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var receiptTask: Task<Void, Never>?
    private var registration: (id: String, task: Task<Void, Error>)?
    private(set) var visible = false
    private var receiptSleeping = false
    private(set) var discarded = false
    private(set) var preparingDiscard = false
    private(set) var sendingFollowUp: String?
    private(set) var followUpWaitNotice: String?
    private(set) var followUpDeliveryRevision = 0
    private var followUpTask: Task<Void, Never>?
    private var launchRequestInFlight = false
    private var restartUnverified = false
    private var matched: [String: Int] = [:]

    static let slowAfter: TimeInterval = 60
    static let waitLimit: TimeInterval = 300
    static let latePoll: TimeInterval = 30
    static let tabGone = "PC のタブが見つかりませんでした。"
    static let launchUnconfirmed = "起動を確認できませんでした。PC の状態を確認してください。"
    static let duplicateWarning = "PC に同じタブが 2 つできることがあります。"

    init(record: Record, archive: LaunchTalkArchive, client: LaunchClient? = nil, recent: RecentSeats? = nil,
         uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         wait: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        id = record.id
        self.record = record
        self.archive = archive
        self.client = client ?? LaunchClient(base: record.base)
        self.recent = recent
        self.uptime = uptime
        self.wait = wait
    }

    var base: String { record.base }
    var sessionID: String? { record.sessionID }
    var draft: String { record.draft }
    var messages: [Message] { record.messages }
    var agentName: String { record.request.target == "codex" ? "Codex" : "Claude" }
    var title: String { record.request.label.isEmpty ? agentName : record.request.label }
    var canRestart: Bool {
        record.failure != nil && sessionID == nil && launchTask == nil && restartTask == nil
            && !discarded && !preparingDiscard && !expired && !messages.contains(where: \.attempted)
    }
    var restartNeedsWarning: Bool { record.result == nil || restartUnverified }
    var checkingRestart: Bool { restartTask != nil }
    var hasPending: Bool { messages.contains(where: \.unresolved) }
    var unsentCount: Int {
        messages.filter { !$0.delivered }.count + followUps.filter { !$0.deliveryUnconfirmed }.count + (draft.isEmpty ? 0 : 1)
    }
    var hasServerReservations: Bool { messages.contains(where: \.mayStillArrive) }
    var followUps: [FollowUp] { record.followUps }
    var hasLaunchBubbles: Bool { !messages.isEmpty || !followUps.isEmpty }
    var waitingFollowUpCount: Int { followUps.filter { !$0.attempted }.count }
    var waitsToSendInOrder: Bool { !discarded && (hasPending || sendingFollowUp != nil || waitingFollowUpCount > 0) }
    private var canStartFollowUp: Bool { foregroundSince != nil && !discarded && !preparingDiscard && !hasPending }
    var expired: Bool { archive.expired(record) }
    private var pastRetention: Bool { archive.pastRetention(record) }
    var retentionNotice: String? {
        guard sessionID == nil, pastRetention else { return nil }
        return "保存期限が過ぎました。入力した文をコピーして、新しい席で送ってください。"
    }
    var acceptsLaunchMessage: Bool { sessionID == nil && !discarded && !preparingDiscard && !pastRetention }
    var phase: Phase {
        if let failure = record.failure { return .failed(failure) }
        if sessionID != nil { return .ready }
        return record.result == nil ? .creating : .booting
    }
    var recoveryStatus: String {
        if waitingFollowUpCount > 0 { return "送信待ち \(waitingFollowUpCount) 件" }
        if sendingFollowUp != nil { return "送信中" }
        if followUps.contains(where: \.deliveryUnconfirmed) { return "送信結果を要確認" }
        if messages.contains(where: { $0.receipt?.status == "expired" }) { return "送れなかった文があります" }
        if hasServerReservations { return "送信中" }
        if unsentCount > 0 { return "未送信 \(unsentCount) 件" }
        if case .failed = phase { return "起動を確認できませんでした" }
        return "起動中"
    }

    func begin() {
        guard launchTask == nil, phase == .creating, !discarded, !preparingDiscard else { return }
        foregroundSince = uptime()
        slow = false
        launchTask = Task { [self] in
            defer { launchTask = nil }
            guard !Task.isCancelled else { return }
            // Record the attempt when storage is available. A tab may still open
            // while the phone can't save messages, and POST is never replayed on reopen.
            _ = save(record)
            launchRequestInFlight = true
            defer { launchRequestInFlight = false }
            do {
                let request = record.request
                let result = try await client.launch(request, agent: LaunchAgent(
                    target: request.target, label: agentName, acceptsSpec: record.acceptsSpec))
                guard !Task.isCancelled else { return }
                guard Destination.validID(result.tabId), Destination.validID(result.sessionId) else {
                    throw LaunchError.unreachable
                }
                recent?.recordLaunch(tabID: result.tabId, target: request.target, label: request.label)
                update { $0.result = result }
                startWatching()
                startReceipts()
            } catch {
                if !Task.isCancelled { update { $0.failure = error.localizedDescription } }
            }
        }
    }

    func resume(recent: RecentSeats? = nil) {
        guard !expired, !discarded else { return }
        if let recent { self.recent = recent }
        if foregroundSince == nil {
            foregroundSince = uptime()
            slow = false
        }
        guard !preparingDiscard else { return }
        if launchTask == nil && phase == .creating {
            update { $0.failure = "前回は PC にタブができたか確認できませんでした。" }
        }
        startWatching()
        startReceipts()
        startFollowUps()
    }

    func suspend() {
        foregroundSince = nil
        stopWatching()
        stopReceipts()
        pauseFollowUps()
    }

    func discard() {
        discarded = true
        suspend()
        launchTask?.cancel()
        restartTask?.cancel()
    }

    func restart() {
        guard canRestart, foregroundSince != nil else { return }
        guard let result = record.result else {
            startNewTab()
            return
        }
        let warned = restartUnverified
        stopWatching()
        restartTask = Task { [self] in
            defer {
                restartTask = nil
                startWatching()
                startReceipts()
            }
            let status = try? await readStatus(result)
            guard !Task.isCancelled, !discarded else { return }
            switch status?.exists {
            case true?:
                restartUnverified = false
                if foregroundSince != nil { foregroundSince = uptime() }
                slow = false
                update { $0.failure = nil }
                connectIfReady(status, on: result)
            case false?:
                if foregroundSince != nil { startNewTab() }
            case nil:
                if warned && foregroundSince != nil { startNewTab() }
                else { restartUnverified = true }
            }
        }
    }

    private func startNewTab() {
        var next = record
        next.startedAt = .now
        next.result = nil
        next.failure = nil
        guard save(next) else { return }
        stopWatching()
        stopReceipts()
        restartUnverified = false
        begin()
    }

    private func startWatching() {
        guard foregroundSince != nil, statusTask == nil, restartTask == nil, !expired, !discarded, !preparingDiscard,
              sessionID == nil, let result = record.result, record.failure != Self.tabGone,
              visible || record.failure == nil else { return }
        statusTask = Task { [self] in
            await waitForSession(result)
            if !Task.isCancelled { statusTask = nil }
        }
    }

    private func stopWatching() {
        statusTask?.cancel()
        statusTask = nil
    }

    nonisolated static func pollWait(attempt: Int, slow: Bool = false) -> Double {
        if slow { return 5 }
        return attempt < 10 ? 0.5 : 2
    }

    private func readStatus(_ result: LaunchResult) async throws -> LaunchStatus {
        try await client.status(workspaceID: result.workspaceId ?? record.request.workspaceID, tabID: result.tabId)
    }

    private func connectIfReady(_ status: LaunchStatus?, on result: LaunchResult) {
        let id = record.request.target == "codex" ? result.sessionId : status?.claudeSessionId
        connect(to: id)
    }

    private func connect(to id: String?) {
        guard let id, Destination.validID(id), sessionID == nil else { return }
        update {
            $0.sessionID = id
            $0.failure = nil
        }
        recent?.recordOpen(sessionID: id)
    }

    func observeTab(_ tab: SessionRow) {
        guard sessionID == nil, !expired, !discarded, !preparingDiscard, restartTask == nil,
              let result = record.result, tab.tabId == result.tabId, tab.terminalSessionId == result.sessionId,
              tab.agent == record.request.target, case .talk(let id)? = Destination.tab(tab) else { return }
        connect(to: id)
        stopWatching()
    }

    private func waitForSession(_ result: LaunchResult) async {
        var reads = 0
        var missing = 0
        while !Task.isCancelled && sessionID == nil && !expired {
            let pause = reads > 0 && record.failure != nil ? Self.latePoll : Self.pollWait(attempt: reads, slow: slow)
            do { try await wait(pause) } catch { return }
            guard !Task.isCancelled else { return }
            let status = try? await readStatus(result)
            guard !Task.isCancelled, let foregroundSince else { return }
            switch status?.exists {
            case true?:
                missing = 0
                restartUnverified = false
                connectIfReady(status, on: result)
                if sessionID != nil { return }
            case false?:
                missing += 1
                if missing >= 3 {
                    update { $0.failure = Self.tabGone }
                    startReceipts()
                    return
                }
            case nil:
                missing = 0
            }
            reads += 1
            // At least this foreground's first status read finishes before declaring a timeout.
            let elapsed = uptime() - foregroundSince
            slow = elapsed >= Self.slowAfter
            if record.failure == nil && elapsed >= Self.waitLimit {
                update { $0.failure = Self.launchUnconfirmed }
            }
            if record.failure != nil && !visible { return }
        }
    }

    func saveDraft(_ text: String) {
        guard text != draft, !discarded, !preparingDiscard else { return }
        guard text.utf8.count <= LaunchTalkArchive.draftBytes else { storageError = true; return }
        var next = record
        next.draftRevision += 1
        next.draft = text
        do {
            try archive.saveDraft(next)
            record = next
            storageError = false
        } catch {
            storageError = true
        }
    }

    func enqueue(_ text: String, afterCursor: Int, clearingDraft: Bool) -> Bool {
        guard acceptsLaunchMessage else { return false }
        let message = Message(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                              text: text, createdAt: .now, afterCursor: afterCursor)
        var next = record
        if clearingDraft {
            next.draftRevision += 1
            next.draft = ""
        }
        next.messages.append(message)
        guard save(next) else { return false }
        startReceipts(wake: true)
        return true
    }

    func enqueueFollowUp(_ text: String, target: TalkTerminalTarget? = nil,
                         conversation: TalkConversationIdentity? = nil) -> Bool {
        guard sessionID != nil, !discarded, !preparingDiscard, !expired else { return false }
        var next = record
        next.followUps.append(.init(id: UUID().uuidString, text: text, createdAt: .now,
                                    terminalTarget: target, conversation: conversation))
        guard save(next) else { return false }
        startFollowUps()
        return true
    }

    private func startFollowUps() {
        guard followUpTask == nil, canStartFollowUp, waitingFollowUpCount > 0,
              let id = sessionID, let result = record.result else { return }
        followUpTask = Task {
            await drainFollowUps(sessionID: id, launch: result)
            followUpTask = nil
            if Task.isCancelled { startFollowUps() }
        }
    }

    private func pauseFollowUps() {
        // Let a write that already started report its result. Only a read or a wait is canceled.
        if sendingFollowUp == nil { followUpTask?.cancel() }
    }

    private func drainFollowUps(sessionID: String, launch: LaunchResult) async {
        var retry = TalkBackoff()
        while !Task.isCancelled, canStartFollowUp, let message = followUps.first(where: { !$0.attempted }) {
            do {
                let deadline = TalkReadDeadline.write()
                // Prepare authentication before checking the input. Keep this
                // room alive through the last GET and both possible dispatches.
                let owner = TalkAnswerRoom.open(base: base, sessionID: sessionID, dry: client.dryRun)
                guard !owner.awaiting, !owner.blocksKey, !owner.keyBusy else { throw TalkWriteError.forbidden }
                _ = try await PocketCSRF.shared.token(base: base, session: client.session, deadline: deadline)
                let proof = TalkSelectionRead(owner)
                let route = try await client.followUpRoute(sessionID: sessionID, launch: launch, agent: record.request.target,
                                                           target: message.terminalTarget, conversation: message.conversation,
                                                           deadline: deadline.pass, proof: proof) { [weak self] in
                    self?.canStartFollowUp == true && self?.followUps.first(where: { !$0.attempted })?.id == message.id
                }
                guard !Task.isCancelled, canStartFollowUp else { return }
                switch route {
                case .wait(let notice):
                    followUpWaitNotice = notice
                case .talk, .terminal:
                    guard let index = followUps.firstIndex(where: { !$0.attempted }) else { return }
                    // The first message may have been removed while the reads were in flight.
                    guard followUps[index].id == message.id else { continue }
                    guard await sendFollowUp(at: index, sessionID: sessionID, route: route, launch: launch,
                                             owner: owner, deadline: deadline, proof: proof) else { return }
                    retry.reset()
                    continue
                }
            } catch TalkComposerScreen.PromptIssue.target {
                guard !Task.isCancelled else { return }
                refuseFollowUp(message.id, notice: "送り先が変わりました。未送信の文をコピーし、今の会話を確かめてください。")
                continue
            } catch ClientError.server(let status, let reason, _, _, _) where
                (status == 404 && reason == "sessionNotAllowed") || (status == 410 && reason == "seatEnded") {
                guard !Task.isCancelled, canStartFollowUp else { return }
                refuseFollowUp(message.id, notice: "PC でこのトークが見つからず、送れませんでした。")
                continue
            } catch {
                guard !Task.isCancelled else { return }
                followUpWaitNotice = "PC とつながり次第、送信を確認します。"
            }
            do { try await Task.sleep(for: .seconds(retry.next())) } catch { return }
        }
    }

    @MainActor private final class FollowUpDispatch { var started = false }
    private func sendFollowUp(at index: Int, sessionID: String, route: LaunchClient.FollowUpRoute,
                              launch: LaunchResult, owner: TalkAnswerRoom, deadline: TalkReadDeadline,
                              proof: TalkSelectionRead) async -> Bool {
        var next = record
        next.followUps[index].attempted = true
        guard save(next) else { return false }
        let message = next.followUps[index]
        sendingFollowUp = message.id
        followUpWaitNotice = nil
        defer { sendingFollowUp = nil }
        do {
            let version = owner.version, key = owner.keyRevision
            let dispatch = FollowUpDispatch()
            let response = try await client.sendFollowUp(message.text, sessionID: sessionID, route: route,
                                                          target: message.terminalTarget, deadline: deadline) {
                @MainActor func current() -> Bool {
                    guard self.canStartFollowUp, self.sendingFollowUp == message.id,
                          self.record.sessionID == sessionID, owner.version == version,
                          owner.keyRevision == key, !owner.awaiting, !owner.blocksKey, !owner.keyBusy,
                          !owner.recordedQuestion, owner.current(owner.attempt?.id), deadline.live else { return false }
                    guard let open = owner.activeScreen else { return true }
                    return open.allowsLaunchWrite && open.snapshot?.terminalTarget == message.terminalTarget
                        && (message.conversation == nil || message.conversation == open.snapshot?.conversation)
                }
                guard current() else { return false }
                if dispatch.started {
                    // Only an explicit pre-write token refusal gets this far.
                    let fresh = try? await self.client.followUpRoute(sessionID: sessionID, launch: launch,
                        agent: self.record.request.target, target: message.terminalTarget,
                        conversation: message.conversation, deadline: deadline.pass, proof: proof, beforeRead: { current() })
                    return fresh == route && current() && proof.current
                }
                guard proof.current else { return false }
                dispatch.started = true
                return true
            }
            if response.result == "delivered" || (response.result == "reserved" && response.id != nil) {
                update { $0.followUps.removeAll { $0.id == message.id } }
                TalkPromptStore(base: base, defaults: TalkLaunch.dryRun ? TalkPromptStore.dryDefaults : .standard)
                    .record(message.text)
                followUpDeliveryRevision += 1
            }
        } catch TalkMutationClient.WritePaused.beforeRequest {
            refuseFollowUp(message.id, notice: "送信していません。PC の会話と入力欄を確かめてください。")
        } catch {
            if !TalkFailure.ambiguous(error) {
                refuseFollowUp(message.id, notice: Self.followUpRefusal(error))
            }
        }
        return true
    }

    private func refuseFollowUp(_ id: String, notice: String) {
        update { value in
            guard let index = value.followUps.firstIndex(where: { $0.id == id }) else { return }
            value.followUps[index].attempted = true
            value.followUps[index].refusal = notice
        }
    }

    private static func followUpRefusal(_ error: Error) -> String {
        if case TalkWriteError.serverResponse(let status, let reason, _, let code) = error {
            if reason == "selectionOpen" { return "PC で返答を待っているため、送れませんでした。" }
            if let notice = Copy.sendHTTPReason(status: status, error: reason, code: code) { return notice + "。" }
        }
        return "PC に送れませんでした。"
    }

    func removeFollowUp(_ id: String) {
        guard sendingFollowUp != id, !preparingDiscard else { return }
        var next = record
        next.followUps.removeAll { $0.id == id }
        _ = save(next)
    }

    func setVisible(_ value: Bool) {
        guard value != visible else { return }
        visible = value
        if value { startWatching() }
        else if record.failure != nil { stopWatching() }
        startReceipts(wake: value)
    }

    private var mayRegister: Bool { !pastRetention && record.failure != Self.tabGone && restartTask == nil }

    private func startReceipts(wake: Bool = false) {
        guard foregroundSince != nil, !discarded, !preparingDiscard, !expired, let result = record.result,
              hasPending else { return }
        expireUnregisteredMessages()
        guard hasPending && (mayRegister || hasServerReservations) else { return }
        if wake && receiptSleeping { stopReceipts() }
        guard receiptTask == nil else { return }
        receiptTask = Task { [self] in
            await watchReceipts(on: result)
            if !Task.isCancelled { receiptTask = nil }
        }
    }

    private func expireUnregisteredMessages() {
        guard pastRetention else { return }
        update { value in
            for index in value.messages.indices where !value.messages[index].attempted && value.messages[index].receipt == nil {
                let message = value.messages[index]
                value.messages[index].receipt = .init(id: message.id, text: message.text, status: "failed",
                                                       createdAt: nil, reason: "localQueueExpired")
            }
        }
    }

    private func stopReceipts() {
        receiptTask?.cancel()
        receiptTask = nil
        receiptSleeping = false
    }

    private func watchReceipts(on result: LaunchResult) async {
        var backoff = TalkBackoff()
        while !Task.isCancelled && hasPending && !expired {
            expireUnregisteredMessages()
            do {
                if let registration {
                    try await registration.task.value
                    continue
                }
                if mayRegister, let index = messages.firstIndex(where: { $0.receipt == nil && !$0.registrationStopped }) {
                    var next = record
                    if !next.messages[index].attempted {
                        next.messages[index].attempted = true
                        guard save(next) else { return }
                    }
                    let message = next.messages[index]
                    // Keep an already-started POST alive when polling stops. A DELETE must follow it,
                    // since canceling a URLSession request cannot retract a write already received by the PC.
                    let task = Task {
                        defer { registration = nil }
                        let receipt = try await register(message, on: result)
                        accept([receipt])
                    }
                    registration = (message.id, task)
                    try await task.value
                    guard !Task.isCancelled else { return }
                    receiptDelayed = false
                    backoff.reset()
                    continue
                }
                guard hasServerReservations else { return }
                try await reloadReservations(on: result)
                if record.failure == Self.tabGone {
                    // With a confirmed missing tab, do not resend uncertain writes.
                    update { record in
                        for index in record.messages.indices where record.messages[index].attempted
                            && record.messages[index].receipt == nil {
                            let message = record.messages[index]
                            record.messages[index].receipt = .init(id: message.id, text: message.text,
                                                                   status: "failed", createdAt: nil)
                        }
                    }
                }
                receiptDelayed = false
                backoff.reset()
                guard hasServerReservations else { return }
                try await waitForReceipt(visible ? 2 : 30)
            } catch {
                if Task.isCancelled { return }
                receiptDelayed = true
                do { try await waitForReceipt(backoff.next()) } catch { return }
            }
        }
    }

    private func waitForReceipt(_ interval: TimeInterval) async throws {
        receiptSleeping = true
        defer { if !Task.isCancelled { receiptSleeping = false } }
        try await Task.sleep(for: .seconds(interval))
    }

    private func register(_ message: Message, on result: LaunchResult) async throws -> TalkReservation {
        do {
            return try await client.reserve(message, on: result)
        } catch TalkWriteError.response(let status, let error) where [400, 403, 404, 409, 429, 507].contains(status) {
            let reason: String
            switch status {
            case 429, 507: reason = "reservationLimit"
            case 404: reason = error == "launchReservationTargetGone" ? error : "reservationRouteUnavailable"
            default: reason = "registrationRefused"
            }
            return .init(id: message.id, text: message.text, status: "failed", createdAt: nil, reason: reason)
        }
    }

    func copyableText(_ id: String) -> String? {
        guard !discarded, !preparingDiscard, let index = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let message = messages[index]
        if message.definitelyUnsent { return message.text }
        guard !message.attempted, message.receipt == nil else { return nil }
        var next = record
        next.messages[index].receipt = .init(id: id, text: message.text, status: "canceled",
                                             createdAt: nil, reason: "stoppedOnPhone")
        if !save(next) {
            // An expired room will not reopen. Stop the message in the still-open room.
            guard sessionID == nil, expired else { return nil }
            record = next
        }
        return message.text
    }

    func canCancel(_ message: Message) -> Bool {
        !discarded && !preparingDiscard && message.canCancel && cancellationErrors[message.id] == nil
    }

    func cancelReservation(_ id: String) async {
        guard let message = messages.first(where: { $0.id == id }), canCancel(message) else { return }
        await attemptCancellation(id)
        if hasPending { startReceipts(wake: true) }
        else { stopReceipts() }
    }

    private func attemptCancellation(_ id: String) async {
        guard !discarded, let result = record.result,
              let index = messages.firstIndex(where: { $0.id == id && $0.mayStillArrive }),
              canceling.insert(id).inserted else { return }
        defer { canceling.remove(id) }
        // An in-flight POST may still reach the PC. Don't start another one after a cancellation request.
        update { $0.messages[index].registrationStopped = true }
        let registrationWasInFlight = registration?.id == id
        if let registration, registrationWasInFlight { _ = await registration.task.result }
        guard !discarded, let message = messages.first(where: { $0.id == id && $0.mayStillArrive }) else { return }
        do {
            try await client.cancelReservation(id, on: result)
            guard !discarded else { return }
            var receipt = message.receipt ?? .init(id: id, text: message.text, status: "pending", createdAt: nil)
            receipt.status = "canceled"
            accept([receipt])
        } catch TalkWriteError.response(404, "reservation not found")
            where message.receipt == nil && !pastRetention {
            if registrationWasInFlight {
                let receipts = try? await reloadReservations(on: result, checking: id)
                if receipts?.contains(where: { $0.id == id }) != true { markNotRegistered([id]) }
            } else {
                markNotRegistered([id])
            }
        } catch {
            try? await reloadReservations(on: result, checking: id)
        }
        guard !discarded else { return }
        cancellationErrors[id] = messages.first(where: { $0.id == id })?.mayStillArrive == true
            ? "送信を止められたか確かめられませんでした。PC で届く可能性があります。" : nil
    }

    func recheckReservation(_ id: String) async {
        guard !discarded, !preparingDiscard, let result = record.result,
              canceling.insert(id).inserted else { return }
        defer { canceling.remove(id) }
        if let receipts = try? await reloadReservations(on: result, checking: id),
           receipts.contains(where: { $0.id == id }) || messages.first(where: { $0.id == id })?.unresolved == false {
            cancellationErrors[id] = nil
        }
        if hasPending { startReceipts(wake: true) }
        else { stopReceipts() }
    }

    @discardableResult
    private func reloadReservations(on result: LaunchResult, checking id: String? = nil) async throws -> [TalkReservation] {
        let checking = messages.filter {
            $0.attempted && $0.unresolved && registration?.id != $0.id && (!canceling.contains($0.id) || $0.id == id)
        }
        let pastRetention = self.pastRetention
        let stopped = Set(checking.filter { $0.registrationStopped && $0.receipt == nil }.map(\.id))
        let receipts = try await client.reservations(on: result)
        try Task.checkCancellation()
        guard !discarded else { return receipts }
        accept(receipts)
        let present = Set(receipts.map(\.id))
        if pastRetention {
            let missing = Set(checking.map(\.id)).subtracting(present)
            update { value in
                for index in value.messages.indices where value.messages[index].unresolved && missing.contains(value.messages[index].id) {
                    let message = value.messages[index]
                    value.messages[index].receipt = .init(id: message.id, text: message.text, status: "failed", createdAt: nil)
                }
            }
        } else {
            markNotRegistered(stopped.subtracting(present))
        }
        return receipts
    }

    private func markNotRegistered(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        update { value in
            for index in value.messages.indices {
                let message = value.messages[index]
                guard ids.contains(message.id), message.receipt == nil else { continue }
                value.messages[index].receipt = .init(id: message.id, text: message.text, status: "failed",
                                                       createdAt: nil, reason: "notRegistered")
            }
        }
    }

    func prepareDiscard() async -> DiscardSummary? {
        guard !discarded, !preparingDiscard else { return nil }
        preparingDiscard = true
        let tabMayOpen = launchRequestInFlight
        stopWatching()
        stopReceipts()
        pauseFollowUps()
        restartTask?.cancel()
        let possible = messages.filter(\.mayStillArrive)
        if !possible.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for message in possible {
                    group.addTask { await self.attemptCancellation(message.id) }
                }
            }
        }
        guard !discarded, preparingDiscard else { return nil }
        let canceled = messages.contains { message in
            message.receipt?.status == "canceled" && possible.contains(where: { $0.id == message.id })
        }
        return DiscardSummary(unsent: unsentCount, reservationsThatMayArrive: messages.filter(\.mayStillArrive).count,
                              followUpsInDoubt: followUps.filter(\.deliveryUnconfirmed).count, tabMayOpen: tabMayOpen,
                              canceledReservations: canceled)
    }

    func abortDiscard() {
        guard !discarded, preparingDiscard else { return }
        preparingDiscard = false
        resumeIfForeground()
    }

    private func resumeIfForeground() {
        guard foregroundSince != nil else { return }
        resume()
    }

    private func accept(_ receipts: [TalkReservation]) {
        update { value in
            for index in value.messages.indices where value.messages[index].unresolved {
                let id = value.messages[index].id
                if let receipt = receipts.first(where: { $0.id == id && $0.text == value.messages[index].text
                    && ["pending", "delivering", "delivered", "failed", "expired", "canceled"].contains($0.status) }) {
                    value.messages[index].receipt = receipt
                }
            }
        }
    }

    /// Pair one displayed user event with at most one submitted message.
    /// The watermark excludes history already visible when that message was written.
    func links(in events: [TalkEvent]) -> [Int: Message] {
        let users = events.filter { $0.role == "user" && $0.cursor != nil }
        var links: [Int: Message] = [:]
        for message in messages where message.attempted && (message.unresolved || message.delivered) {
            if let cursor = matched[message.id] {
                links[cursor] = message
                continue
            }
            let since = TalkActivity.date(message.receipt?.createdAt)
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let match = users.first { event in
                guard let cursor = event.cursor, links[cursor] == nil, cursor > message.afterCursor,
                      event.text.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return false }
                guard let since, let date = event.date else { return true }
                return date >= since.addingTimeInterval(-1) // The transcript can round to seconds.
            }
            if let cursor = match?.cursor { links[cursor] = message }
        }
        return links
    }

    func historyDisplayed(_ links: [Int: Message]) {
        for (cursor, message) in links where message.delivered { matched[message.id] = cursor }
    }

    private func update(_ edit: (inout Record) -> Void) {
        guard !discarded else { return }
        var next = record
        edit(&next)
        guard next != record else { return }
        if !save(next) { record = next }
        startFollowUps()
    }

    private func save(_ next: Record) -> Bool {
        guard !discarded else { return false }
        var next = next
        let retained = Set(next.messages.filter(\.delivered).suffix(LaunchTalkArchive.messageLimit).map(\.id))
        next.messages.removeAll { $0.delivered && !retained.contains($0.id) }
        do {
            try archive.save(next)
            record = next
            storageError = false
            return true
        } catch {
            storageError = true
            return false
        }
    }
}

extension LaunchTalk.Message {
    private enum CodingKeys: String, CodingKey { case id, text, createdAt, afterCursor, attempted, receipt, registrationStopped }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(String.self, forKey: .id)
        text = try value.decode(String.self, forKey: .text)
        createdAt = try value.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        afterCursor = try value.decodeIfPresent(Int.self, forKey: .afterCursor) ?? -1
        receipt = try value.decodeIfPresent(TalkReservation.self, forKey: .receipt)
        attempted = try value.decodeIfPresent(Bool.self, forKey: .attempted) ?? (receipt != nil)
        registrationStopped = try value.decodeIfPresent(Bool.self, forKey: .registrationStopped) ?? false
    }
}

extension LaunchTalk.Record {
    private enum CodingKeys: String, CodingKey {
        case id, base, request, acceptsSpec, startedAt, result, sessionID, failure, draft, draftRevision, messages, followUps
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        base = try value.decode(String.self, forKey: .base)
        request = try value.decode(LaunchRequest.self, forKey: .request)
        acceptsSpec = try value.decodeIfPresent(Bool.self, forKey: .acceptsSpec) ?? false
        startedAt = try value.decodeIfPresent(Date.self, forKey: .startedAt) ?? .now
        result = try value.decodeIfPresent(LaunchResult.self, forKey: .result)
        sessionID = try value.decodeIfPresent(String.self, forKey: .sessionID)
        failure = try value.decodeIfPresent(String.self, forKey: .failure)
        draft = try value.decodeIfPresent(String.self, forKey: .draft) ?? ""
        draftRevision = try value.decodeIfPresent(Int.self, forKey: .draftRevision) ?? 0
        messages = try value.decodeIfPresent([LaunchTalk.Message].self, forKey: .messages) ?? []
        followUps = try value.decodeIfPresent([LaunchTalk.FollowUp].self, forKey: .followUps) ?? []
    }
}

@MainActor
final class LaunchTalkArchive {
    enum SaveError: Error { case full, unreadable }
    nonisolated static let retention: TimeInterval = 7 * 24 * 60 * 60
    static let roomLimit = 12
    static let messageLimit = 10
    static let messageBytes = 64 * 1024
    static let draftBytes = 16 * 1024

    private let file: URL?
    private struct DraftCopy: Codable {
        let revision: Int
        let text: String
    }

    private var blocksWrites = false
    private(set) var notice: String?
    private(set) var records: [LaunchTalk.Record] = []

    private let now: @MainActor () -> Date
    func pastRetention(_ record: LaunchTalk.Record) -> Bool {
        now().timeIntervalSince(record.startedAt) >= Self.retention
    }
    func expired(_ record: LaunchTalk.Record) -> Bool { pastRetention(record) && record.followUps.isEmpty }

    init(file: URL?, now: @escaping @MainActor () -> Date = { .now }) {
        self.now = now
        self.file = file
        guard let file else { return }
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        } catch {
            blockWrites()
            return
        }
        do {
            let saved = try JSONDecoder().decode([LaunchTalk.Record].self, from: data).map { stored in
                var record = stored
                if let data = try? Data(contentsOf: draftFile(file, record.id)),
                   let copy = try? JSONDecoder().decode(DraftCopy.self, from: data), copy.revision > record.draftRevision {
                    record.draft = copy.text
                    record.draftRevision = copy.revision
                }
                return record
            }
            records = current(saved)
            removeDrafts(of: saved, except: records, beside: file)
        } catch {
            let backup = file.appendingPathExtension("backup-\(UUID().uuidString)")
            do {
                try data.write(to: backup, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
                notice = "この iPhone に保存した未送信の記録を読み込めませんでした。PC で届いたかを確認し、未送信の文を入力し直してください。"
            } catch {
                blockWrites()
            }
        }
    }

    private func blockWrites() {
        blocksWrites = true
        notice = "この iPhone に保存した未送信の記録を読み込めませんでした。アプリを開き直してから、送っていない文を確認してください。"
    }

    static func appFile() -> URL? {
        let folder = URL.applicationSupportDirectory
        if let name = TalkLaunch.argument("-PocketStubLaunchArchive"), LaunchTalkStubFixture.launchActive,
           let id = UUID(uuidString: name) {
            return folder.appending(path: "launch-outbox-\(id).json")
        }
        return PocketStore.isTesting || PocketStub.active || TalkLaunch.dryRun ? nil : folder.appending(path: "launch-outbox.json")
    }

    func saveDraft(_ record: LaunchTalk.Record) throws {
        guard !blocksWrites else { throw SaveError.unreadable }
        guard record.draft.utf8.count <= Self.draftBytes, !expired(record) else { throw SaveError.full }
        guard let file, record.needsSlot, let index = records.firstIndex(where: { $0.id == record.id }) else {
            try save(record)
            return
        }
        let copy = DraftCopy(revision: record.draftRevision, text: record.draft)
        try JSONEncoder().encode(copy).write(to: draftFile(file, record.id),
                                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        records[index].draft = record.draft
        records[index].draftRevision = record.draftRevision
    }

    private func draftFile(_ archive: URL, _ id: UUID) -> URL {
        archive.appendingPathExtension("draft-\(id.uuidString)")
    }

    private func removeDrafts(of old: [LaunchTalk.Record], except kept: [LaunchTalk.Record], beside file: URL) {
        let ids = Set(kept.map(\.id))
        for record in old where !ids.contains(record.id) {
            try? FileManager.default.removeItem(at: draftFile(file, record.id))
        }
    }

    func save(_ record: LaunchTalk.Record) throws {
        guard !blocksWrites else { throw SaveError.unreadable }
        var next = current(records).filter { $0.id != record.id }
        // An unconnected room can cross the deadline between the tap and this save.
        let expired = self.expired(record)
        if expired && record.sessionID == nil && record.needsRecovery { throw SaveError.full }
        if record.needsSlot && !expired {
            var stored = record
            let unsent = stored.messages.filter { !$0.delivered }
            guard next.count < Self.roomLimit, unsent.count <= Self.messageLimit,
                  unsent.reduce(0, { $0 + $1.text.utf8.count }) <= Self.messageBytes,
                  stored.followUps.count <= Self.messageLimit,
                  stored.followUps.reduce(0, { $0 + $1.text.utf8.count }) <= Self.messageBytes,
                  stored.draft.utf8.count <= Self.draftBytes else { throw SaveError.full }
            if stored.sessionID != nil { stored.messages = unsent }
            next.append(stored)
        }
        try replace(with: next)
    }

    func discard(_ id: UUID) throws {
        try replace(with: records.filter { $0.id != id })
    }

    private func current(_ records: [LaunchTalk.Record]) -> [LaunchTalk.Record] {
        records.filter { $0.needsSlot && !expired($0) }
    }

    private func replace(with next: [LaunchTalk.Record]) throws {
        guard next != records else { return }
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            removeDrafts(of: records, except: next, beside: file)
        }
        records = next
    }
}

@MainActor @Observable
final class LaunchTalks {
    static let shared = LaunchTalks(archive: LaunchTalkArchive(file: LaunchTalkArchive.appFile()))
    private let archive: LaunchTalkArchive
    private(set) var rooms: [LaunchTalk] = []
    private var foregroundBase: String?

    init(archive: LaunchTalkArchive) {
        self.archive = archive
        rooms = archive.records.map { LaunchTalk(record: $0, archive: archive) }
    }

    enum StartError: LocalizedError {
        case queueFull, initialMessageNotSaved, dryRun

        var errorDescription: String? {
            switch self {
            case .queueFull: Copy.launchQueueFull
            case .initialMessageNotSaved: Copy.documentAskStorageFailed
            case .dryRun: Copy.seatEntryDryRun
            }
        }
    }

    func start(base: String, request: LaunchRequest, agent: LaunchAgent, recent: RecentSeats) -> LaunchTalk? {
        try? startRoom(base: base, request: request, agent: agent, recent: recent,
                       firstMessage: nil, client: LaunchClient(base: base))
    }

    func start(base: String, request: LaunchRequest, agent: LaunchAgent, recent: RecentSeats,
               firstMessage: String, client: LaunchClient) throws -> LaunchTalk {
        try startRoom(base: base, request: request, agent: agent, recent: recent,
                      firstMessage: firstMessage, client: client)
    }

    private func startRoom(base: String, request: LaunchRequest, agent: LaunchAgent, recent: RecentSeats,
                           firstMessage: String?, client: LaunchClient) throws -> LaunchTalk {
        guard !client.dryRun else { throw StartError.dryRun }
        rooms.removeAll { room in
            guard room.expired || !room.record.needsSlot else { return false }
            room.suspend()
            return true
        }
        guard rooms.filter({ $0.record.needsSlot }).count < LaunchTalkArchive.roomLimit else { throw StartError.queueFull }
        let room = LaunchTalk(record: .init(id: UUID(), base: base, request: request, acceptsSpec: agent.acceptsSpec),
                              archive: archive, client: client, recent: recent)
        // A document may hand off its instruction before the new talk paints.
        // Persist it through the same queue as typed messages before any launch POST.
        if let firstMessage, !room.enqueue(firstMessage, afterCursor: -1, clearingDraft: false) {
            throw StartError.initialMessageNotSaved
        }
        rooms.append(room)
        room.begin()
        return room
    }

    var storageNotice: String? { archive.notice }

    func recovering(base: String) -> [LaunchTalk] {
        rooms.filter { $0.base == base && !$0.expired && $0.record.needsSlot }
            .sorted { $0.record.startedAt > $1.record.startedAt }
    }

    func room(sessionID: String, base: String) -> LaunchTalk? {
        rooms.first { $0.base == base && $0.sessionID == sessionID }
    }

    func observeOverview(_ overview: Overview, base: String) {
        guard base == foregroundBase, rooms.contains(where: { $0.base == base && $0.sessionID == nil }) else { return }
        let tabs = overview.rows.flatMap { ($0.panes ?? []).flatMap { $0.tabs ?? [] } }
        let keyedTabs = Dictionary(grouping: tabs, by: \.tabId)
        for room in rooms where room.base == base && room.sessionID == nil {
            guard let tabID = room.record.result?.tabId, let matches = keyedTabs[tabID], matches.count == 1 else { continue }
            room.observeTab(matches[0])
        }
    }

    func setForeground(base: String?, recent: RecentSeats) {
        foregroundBase = base
        for room in rooms {
            if room.base == base && !room.expired {
                room.resume(recent: recent)
            } else {
                room.suspend()
            }
        }
    }

    func discard(_ room: LaunchTalk) -> Bool {
        do {
            try archive.discard(room.id)
            room.discard()
            rooms.removeAll { $0.id == room.id }
            return true
        } catch {
            room.abortDiscard()
            return false
        }
    }
}
