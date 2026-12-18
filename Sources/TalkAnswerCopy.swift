import Foundation
import Observation

enum TalkAnswerCopy {
    static let optionsOnPC = "選べない項目は PC で操作してください"
    static let sending = "回答を送っています…"
    static let advancing = "回答を保存しました。次の質問を確認しています…"
    static let review = "最後の確認です。「回答を送信」で確定します。"
    static let nextQuestion = "回答を保存しました。続けて質問に答えてください。"
    static let submitted = "回答を送信しました。作業の再開を確認しています。"
    static let resumed = "回答を送信し、作業の再開を確認しました。"
    static let submittedWaiting = "回答は送信しました。届いたかは PC の会話で確かめてください。"
    static let received = "回答が届きました。作業の再開はまだ確認できていません。"
    static let pcCheck = "PC で質問が閉じ、通常の入力欄に戻ったことを確かめてください。"
    static let checking = "回答が届いたか確認しています…"
    static let unconfirmed = "回答が届いたか確認できません。"
    static let previous = "前の回答が届きました。"
    static let changed = "前の回答が届いたか確認できません。新しい質問を確認してください。"
    static let unknown = "回答が届いたか確認できません。重ねて送らず、もう一度確かめてください。"
    static let readFailed = "質問の状態を確認できませんでした。回答を重ねて送らず、もう一度確かめてください。"

    static func blocked(_ reason: String?) -> String {
        switch reason {
        case "conversationUnavailable": "回答先の会話を確認できません。"
        case "stateUnavailable": "PC の状態を確認できません。"
        case "transcriptMissing", "transcriptAmbiguous", "transcriptUnstable", "transcriptOutside",
             "transcriptIncomplete", "transcriptCorrupt", "questionIdMissing", "pendingQuestionMismatch":
            "質問の記録を確認できません。"
        default: "この質問は PC で確認してください。"
        }
    }
    static func failure(_ error: Error) -> (message: String, permitsRetryAfterRead: Bool) {
        if case TalkMutationClient.WritePaused.beforeRequest = error {
            return ("回答は送信していません。最新の質問を確認しています。", true)
        }
        if case TalkWriteError.response(_, let code) = error {
            switch code {
            case "conversationUnavailable", "stateUnavailable": return (blocked(code), true)
            case "askChanged": return ("PC側の質問が変わりました。最新の質問を確認しています。", true)
            case "askBusy": return ("別の回答を処理中です。質問の状態を確認しています。", true)
            case "askReviewUnsupported": return ("この確認画面を送信できませんでした。PC側で回答を確認してください。", false)
            case "askInvalid": return ("選択した回答を確認できませんでした。最新の選択肢を確認してください。", true)
            case "askFreeTextLeft": return (TalkAskFreeCopy.left, false)
            // The server said no before any text was typed on the PC (for vim, after the number key):
            // the same question can be answered again at once.
            case "askFreeTextTooLong", "askFreeTextVim", "askFreeTextInvalid":
                return (TalkAskFreeCopy.refusal(code) ?? unknown, true)
            case "askUnavailable", "bridgeUnavailable": return ("PCの質問へ接続できませんでした。接続が戻ってから、もう一度確かめてください。", true)
            default: break
            }
        }
        return (unknown, false)
    }

    static func questionKey(_ ask: TalkAsk) -> String {
        // The typing row's label turns into whatever is left typed on the PC, so it is not part of the question.
        let options: [[String: Any]] = (ask.options ?? []).map { option in
            let typing = option.role == "typeSomething"
            return ["index": option.index.map { $0 as Any } ?? NSNull(), "role": option.role ?? "",
                    "label": typing ? "" : option.label ?? "", "description": typing ? "" : option.description ?? ""]
        }
        let tabs: [[String: Any]] = (ask.tabs ?? []).map { tab in
            ["label": tab.label ?? "", "active": tab.active == true, "answered": tab.answered == true]
        }
        let value: [String: Any] = ["kind": ask.kind ?? "", "question": ask.question ?? "",
                                    "header": ask.header ?? "", "multi": ask.multi_select == true,
                                    "options": options, "tabs": tabs, "review": ask.review_answers ?? [:]]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct TalkAnswerAttempt: Codable, Sendable {
    enum Outcome: String, Codable, Sendable { case unconfirmed, advanced, delivered, rejected }
    var id = UUID().uuidString
    var questionKey: String
    var agyFingerprint: String? = nil
    var requestID: String? = nil
    var step: String? = nil
    var checksReceipt: Bool? = nil
    var receiptDeadline: Date? = nil
    var originalFingerprint: String? = nil
    var legacyCleared: Bool? = nil
    var sentWithoutReceipt: Bool? = nil
    var refusedFingerprint: String? = nil
    var outcome: Outcome = .unconfirmed
    var permitsRetryAfterRead = false
    var message = TalkAnswerCopy.unknown

    // One request can span several tabs and a final review. A re-rendered header
    // or a new screen fingerprint does not start another step.
    static func step(of ask: TalkAsk) -> String {
        if ask.kind == "review" { return "review" }
        if let index = ask.tabs?.firstIndex(where: { $0.active == true }) { return "tab:\(index)" }
        if ask.kind == "tabbed" { return "prompt:" + (ask.question ?? "") }
        return "single"
    }
    func sameContent(as ask: TalkAsk) -> Bool {
        // The PC can append a redraw marker to the header after a refusal.
        // Compare the prompt, choices, tabs and review data independently.
        guard let saved = try? JSONSerialization.jsonObject(with: Data(questionKey.utf8)) as? [String: Any],
              let header = saved["header"] as? String else { return false }
        var current = ask
        current.header = header
        return questionKey == TalkAnswerCopy.questionKey(current)
    }
    func matches(_ ask: TalkAsk, in value: TalkAskResponse) -> Bool {
        if let agyFingerprint {
            return value.fingerprint.map { $0.isEmpty || $0 == agyFingerprint } ?? true
        }
        if let requestID, let current = value.answerRequestID {
            return requestID == current && (step == nil || step == Self.step(of: ask))
        }
        // A legacy redraw can change either the title or the fingerprint.
        // A submitted prompt is still the same if either identifier survives.
        if requestID == nil, outcome == .unconfirmed, let originalFingerprint, !originalFingerprint.isEmpty,
           value.fingerprint == originalFingerprint { return true }
        return questionKey == TalkAnswerCopy.questionKey(ask)
    }
}

struct TalkAnswerJournal {
    let key: String
    var defaults: UserDefaults = .standard

    init(base: String, sessionID: String, defaults: UserDefaults = .standard) {
        key = "talk.native.answer-attempt:\(base):\(sessionID)"
        self.defaults = defaults
    }
    func load() -> TalkAnswerAttempt? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TalkAnswerAttempt.self, from: data)
    }
    func save(_ attempt: TalkAnswerAttempt?) {
        if let attempt, let data = try? JSONEncoder().encode(attempt) { defaults.set(data, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
}

// Keep the read's original serial through actor hops. Checking the latest
// serial only after returning to the caller could adopt a different read.
@MainActor final class TalkSelectionRead {
    private let room: TalkAnswerRoom
    private var serial: Int?
    init(_ room: TalkAnswerRoom) { self.room = room }
    func begin() { serial = room.startRead() }
    var current: Bool { serial == room.readSerial }

    // Only a completed, ordinary poll can lead to another preflight. An
    // unrelated writer, a failed poll and a read still pending at the
    // original deadline all leave the old proof invalid.
    func newerClearPoll(until deadline: TalkReadDeadline) async -> Int? {
        guard let serial else { return nil }
        while let poll = room.latestPoll, poll.after == serial, deadline.live {
            let stream = poll.completion.stream
            let clear = await withTaskGroup(of: Bool.self) { tasks in
                tasks.addTask {
                    var iterator = stream.makeAsyncIterator()
                    return await iterator.next() == true
                }
                tasks.addTask {
                    try? await Task.sleep(until: deadline.end, clock: .continuous)
                    return false
                }
                defer { tasks.cancelAll() }
                return await tasks.next() == true
            }
            if room.readSerial == poll.serial { return clear && deadline.live ? poll.serial : nil }
        }
        return nil
    }
}

// A POST can outlive its view. Every writer for this destination consults the
// same operation on the main actor, including notification actions.
@MainActor @Observable final class TalkAnswerRoom {
    private static let rooms = NSMapTable<NSString, TalkAnswerRoom>.strongToWeakObjects()
    static func open(base: String, sessionID: String, dry: Bool = false) -> TalkAnswerRoom {
        let journal = TalkAnswerJournal(base: base, sessionID: sessionID)
        let key = ((dry ? "dry:" : "") + journal.key) as NSString
        if let room = rooms.object(forKey: key) { return room }
        let room = TalkAnswerRoom(journal: dry ? nil : journal)
        #if DEBUG
        if dry, let prior = TalkSelectStubFixture.interruptedAnswer(sessionID) { room.restore(prior) }
        #endif
        if !sessionID.isEmpty { rooms.setObject(room, forKey: key) }
        return room
    }

    private let journal: TalkAnswerJournal?
    private(set) var attempt: TalkAnswerAttempt?
    private(set) var version = 0
    private(set) var posting: String?
    var awaiting = false
    var needsPC = false
    private struct Notice {
        let text: String
        let successID: String?
    }
    private var status: Notice?
    var notice: String? {
        get { status?.text }
        set { status = newValue.map { Notice(text: $0, successID: nil) } }
    }
    func success(_ text: String, for id: String) {
        guard current(id) else { return }
        status = Notice(text: text, successID: id)
    }
    func clearSuccessOnTransition(to value: TalkAskResponse) {
        guard let id = status?.successID else { return }
        if value.hasOperation || value.ask != nil || value.pcRequired == true
            || (value.pending != nil && !value.closedExplanation)
            || (value.answerRequestID != nil && (attempt?.id != id || attempt?.requestID != value.answerRequestID)) {
            status = nil
        }
    }
    @ObservationIgnored weak var visible: TalkStore?
    @ObservationIgnored weak var activeScreen: TalkStore?
    weak var checker: TalkStore?
    var checking: Bool { checker != nil }
    var keyBusy: Bool { keyLease != nil }
    private(set) var keyRevision = 0
    // All /ask consumers for this destination share a latest-started order.
    // A new read immediately revokes an older proof, even before it finishes.
    @ObservationIgnored private(set) var readSerial = 0
    private(set) var recordedQuestion = false
    struct Poll {
        let after: Int
        let serial: Int
        let completion = AsyncStream<Bool>.makeStream()
    }
    @ObservationIgnored private(set) var latestPoll: Poll?
    func startRead() -> Int {
        latestPoll?.completion.continuation.finish()
        latestPoll = nil
        readSerial += 1
        return readSerial
    }
    func startPoll() -> Poll {
        let after = latestPoll?.after ?? readSerial
        let poll = Poll(after: after, serial: startRead())
        latestPoll = poll
        return poll
    }
    private(set) var unansweredReview = false
    func observe(_ selection: TalkAskResponse) {
        unansweredReview = selection.answerBlockedReason == "reviewUnanswered" || selection.dialog?.hasUnansweredItem == true
        recordedQuestion = selection.ask != nil || selection.picker != nil || selection.dialog != nil
            || (selection.pending != nil && !selection.closedExplanation) || selection.hasDeliveryHold
            || selection.pcRequired == true
    }


    // A reader can return to ordinary chat without proving delivery. Keep
    // the no-repost record independent of both the composer and the notice.
    private var protectedIDs: [String: String] = [:]
    private var manualOnly: [String: String] = [:]
    private(set) var interruptedPost: String?
    func permitManualChoice(_ operation: TalkAnswerAttempt, for value: TalkAskResponse) -> Bool {
        guard operation.id == interruptedPost, current(operation.id), posting == nil,
              let id = operation.requestID, value.answerRequestID == id,
              value.deliveryState == "notSent", value.canAnswer == true, value.permitsCardAnswer,
              let ask = value.ask, operation.step == TalkAnswerAttempt.step(of: ask),
              operation.sameContent(as: ask),
              value.lastAnswer == nil || (value.lastAnswer?.requestId?.isEmpty == false
                  && value.lastAnswer?.result == "delivered" && value.lastAnswer?.requestId != id)
        else { return false }
        // Save the restriction before retiring the interrupted POST. An
        // outstanding notification must never make this choice for the user.
        manualOnly[id] = operation.originalFingerprint ?? ""
        if let journal { journal.defaults.set(manualOnly, forKey: journal.key + ":manual-only") }
        return true
    }
    // A clean /ask read alone cannot prove that the terminal is ready. Carry
    // this requirement across clearing a hold, reopening, and app relaunch.
    private(set) var checkComposer = false
    func requireComposerCheck() {
        guard !checkComposer else { return }
        checkComposer = true
        if let journal { journal.defaults.set(true, forKey: journal.key + ":check-composer") }
    }
    // A resolved 409 no longer owns the keyboard. It still forbids answering
    // that target without explicit, fresh permission, even across another ask.
    private var refusals: [TalkAnswerAttempt] = []
    private func saveRefusals() {
        if let journal, let data = try? JSONEncoder().encode(refusals) {
            journal.defaults.set(data, forKey: journal.key + ":refused")
        }
    }
    private func rememberRefusal(_ operation: TalkAnswerAttempt?) {
        guard let operation, operation.refusedFingerprint != nil,
              !refusals.contains(where: { $0.id == operation.id }) else { return }
        refusals.append(operation)
        saveRefusals()
    }
    private func refusalMatches(_ operation: TalkAnswerAttempt, _ value: TalkAskResponse) -> Bool {
        guard let ask = value.ask else { return false }
        if let id = operation.requestID, let next = value.answerRequestID { return id == next }
        return value.fingerprint == operation.refusedFingerprint || operation.matches(ask, in: value)
    }
    func refusal(for value: TalkAskResponse, fresh: Bool = false) -> String? {
        guard !refusals.isEmpty, value.ask != nil else { return nil }
        if fresh, value.permitsCardAnswer, value.canAnswer == true {
            let count = refusals.count
            refusals.removeAll {
                ($0.requestID == nil || $0.requestID == value.answerRequestID) && refusalMatches($0, value)
            }
            if count != refusals.count { saveRefusals() }
        }
        return refusals.first(where: { refusalMatches($0, value) })?.message
    }

    private var keyLease: String?
    var blocksKey: Bool { checking || needsPC || posting != nil || (awaiting && attempt?.outcome == .unconfirmed) }
    func claimKey(_ id: String) -> Bool {
        guard !blocksKey, keyLease == nil || keyLease == id, current(attempt?.id) else { return false }
        if keyLease == nil { keyRevision += 1 }
        keyLease = id
        return true
    }
    func releaseKey(_ id: String) {
        if keyLease == id { keyLease = nil }
    }
    func allowsNotification(id: String?, fingerprint: String, key: String? = nil) -> Bool {
        if let id {
            guard manualOnly[id] == nil else { return false }
        } else if !fingerprint.isEmpty && manualOnly.values.contains(fingerprint) { return false }
        guard current(attempt?.id), posting == nil, !checking, !awaiting, !needsPC,
              keyLease == nil || keyLease == key, !protects(id, fingerprint: fingerprint) else { return false }
        if let attempt, attempt.outcome == .delivered {
            if let id, let prior = attempt.requestID { return id != prior }
            return attempt.originalFingerprint != fingerprint
        }
        return true
    }
    func protects(_ id: String?, fingerprint: String? = nil) -> Bool {
        if let attempt, attempt.outcome == .unconfirmed, let target = attempt.requestID {
            if let id { return id == target || protectedIDs[id] != nil }
            if let fingerprint, !fingerprint.isEmpty, fingerprint == attempt.originalFingerprint { return true }
        }
        if let id { return protectedIDs[id] != nil }
        guard let fingerprint, !fingerprint.isEmpty else { return false }
        return protectedIDs.values.contains(fingerprint)
    }
    func preventRepost(_ operation: TalkAnswerAttempt) {
        guard let id = operation.requestID, current(operation.id) else { return }
        protectedIDs[id] = operation.originalFingerprint ?? ""
        if let journal { journal.defaults.set(protectedIDs, forKey: journal.key + ":no-repost") }
    }
    private init(journal: TalkAnswerJournal?) {
        self.journal = journal
        if let journal {
            manualOnly = journal.defaults.dictionary(forKey: journal.key + ":manual-only") as? [String: String] ?? [:]
            protectedIDs = journal.defaults.dictionary(forKey: journal.key + ":no-repost") as? [String: String] ?? [:]
            if let data = journal.defaults.data(forKey: journal.key + ":refused") {
                refusals = (try? JSONDecoder().decode([TalkAnswerAttempt].self, from: data)) ?? []
            }
            checkComposer = !protectedIDs.isEmpty || journal.defaults.bool(forKey: journal.key + ":check-composer")
        }
        restore(journal?.load())
    }
    private func restore(_ saved: TalkAnswerAttempt?) {
        posting = nil
        var restored = saved
        if restored?.outcome == .unconfirmed, restored?.requestID != nil, restored?.checksReceipt == nil {
            // No POST outcome made it to disk. The first visible read must
            // reconcile a receipt before any empty response can retire this ID.
            restored?.checksReceipt = true
        }
        interruptedPost = restored.flatMap {
            $0.outcome == .unconfirmed && $0.requestID != nil && $0.checksReceipt == true
                && $0.receiptDeadline == nil && $0.sentWithoutReceipt != true && $0.refusedFingerprint == nil ? $0.id : nil
        }
        attempt = restored
        rememberRefusal(saved)
        if let saved, saved.agyFingerprint == nil { requireComposerCheck() }
        awaiting = saved.map { $0.outcome != .delivered || ($0.requestID == nil && $0.legacyCleared != true) } ?? false
        needsPC = saved?.refusedFingerprint != nil
        status = saved.map { Notice(text: $0.message, successID: $0.outcome == .delivered ? $0.id : nil) }
        version += 1
    }
    // Recheck on the far side of every suspension. Never clear a newer
    // journal entry just because its question or fingerprint is identical.
    func current(_ id: String?) -> Bool {
        guard attempt?.id == id else { return false }
        if let journal {
            let saved = journal.load()
            if saved?.id != id { restore(saved); return false }
        }
        return true
    }
    func begin(_ value: TalkAnswerAttempt) -> Bool {
        guard posting == nil, !checking, keyLease == nil, !awaiting, current(attempt?.id) else { return false }
        posting = value.id
        if value.agyFingerprint == nil { requireComposerCheck() }
        awaiting = true
        notice = TalkAnswerCopy.sending
        attempt = value
        var inFlight = value
        // One journal write records both the ID and what to do on recovery.
        // The live room is still posting and cannot start a receipt read.
        if value.requestID != nil { inFlight.checksReceipt = true }
        journal?.save(inFlight)
        version += 1
        return true
    }
    func finish(_ id: String) {
        if posting == id { posting = nil }
    }
    @discardableResult func replace(_ value: TalkAnswerAttempt?, matching id: String?) -> Bool {
        guard current(id), value == nil || value?.id == id else { return false }
        attempt = value
        rememberRefusal(value)
        journal?.save(value)
        version += 1
        return true
    }
}
