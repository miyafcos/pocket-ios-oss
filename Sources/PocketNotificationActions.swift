import CoreFoundation
import Foundation
import UserNotifications
import os

enum PocketNotificationCategories {
    static func make() -> Set<UNNotificationCategory> {
        var categories: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: "pocket.waiting", actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "pocket.approve", actions: [
                UNNotificationAction(identifier: "pocket.yes", title: "はい", options: []),
                UNNotificationAction(identifier: "pocket.no", title: "いいえ", options: [.destructive])
            ], intentIdentifiers: [], options: [])
        ]
        for count in 2...4 {
            let actions = (1...count).map {
                UNNotificationAction(identifier: "pocket.opt\($0)", title: String($0), options: [])
            }
            categories.insert(UNNotificationCategory(identifier: "pocket.choice\(count)", actions: actions,
                                                     intentIdentifiers: [], options: []))
        }
        return categories
    }
}

struct PocketNotificationAnswer: Equatable, Sendable {
    enum Choice: Equatable, Sendable { case key(String), option(Int, count: Int) }
    var target: String
    var fingerprint: String
    var choice: Choice
    var requestID: String? = nil

    static func validFingerprint(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { "0123456789abcdefABCDEF".unicodeScalars.contains($0) }
    }

    static func hasMismatchedTerminalTarget(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let pocket = userInfo["pocket"] as? [String: Any] else { return false }
        let target = (pocket["answer"] as? [String: Any])?["target"] as? String
        let talk = (pocket["talk"] ?? userInfo["talk"]) as? String
        guard talk?.hasPrefix("term:") == true || target?.hasPrefix("pty-") == true else { return false }
        guard let target, Destination.validID(target) else { return true }
        return pocket["session"] as? String != target || pocket["talk"] as? String != "term:" + target
    }

    static func parse(actionIdentifier: String, categoryIdentifier: String, userInfo: [AnyHashable: Any]) -> Self? {
        guard !hasMismatchedTerminalTarget(userInfo),
              let pocket = userInfo["pocket"] as? [String: Any],
              let answer = pocket["answer"] as? [String: Any],
              let target = answer["target"] as? String, Destination.validID(target),
              let talk = pocket["talk"] as? String, talk == target || talk == "term:" + target,
              let fingerprint = answer["fingerprint"] as? String, validFingerprint(fingerprint) else { return nil }
        let choice: Choice
        switch actionIdentifier {
        case "pocket.yes", "pocket.no":
            guard categoryIdentifier == "pocket.approve",
                  answer["via"] as? String == "key", answer["yes"] as? String == "enter",
                  answer["no"] as? String == "esc" else { return nil }
            choice = .key(actionIdentifier == "pocket.yes" ? "enter" : "esc")
        case "pocket.opt1", "pocket.opt2", "pocket.opt3", "pocket.opt4":
            guard answer["via"] as? String == "ask", let number = answer["count"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (2...4).contains(number.intValue), number.doubleValue == Double(number.intValue),
                  categoryIdentifier == "pocket.choice\(number.intValue)",
                  let index = Int(actionIdentifier.suffix(1)), index <= number.intValue else { return nil }
            choice = .option(index, count: number.intValue)
        default: return nil
        }
        let requestID = answer["requestId"] as? String
        if answer["requestId"] != nil && requestID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return nil
        }
        return Self(target: target, fingerprint: fingerprint, choice: choice, requestID: requestID)
    }
}

/// A collapse ID identifies a seat, not a notification. Preserve the timestamp's
/// JSON scalar without assuming a date format or coercing text into a number.
struct PocketNotificationIdentity: Codable, Equatable, Sendable {
    enum Timestamp: Codable, Equatable, Sendable { case number(String), text(String) }
    var identifier: String
    var at: Timestamp
    var fingerprint: String

    static func parse(identifier: String, userInfo: [AnyHashable: Any]) -> Self? {
        guard let pocket = userInfo["pocket"] as? [String: Any],
              let answer = pocket["answer"] as? [String: Any],
              let fingerprint = answer["fingerprint"] as? String,
              PocketNotificationAnswer.validFingerprint(fingerprint) else { return nil }
        let at: Timestamp
        if let number = pocket["at"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            // Keep integer timestamps exact, including values beyond Double's
            // integer precision. Normalise an integral float only without loss.
            var scalar = number.stringValue
            if ["f", "d"].contains(String(cString: number.objCType)), !(number is NSDecimalNumber) {
                if let integer = Int64(exactly: number.doubleValue) { scalar = String(integer) }
                else if let integer = UInt64(exactly: number.doubleValue) { scalar = String(integer) }
            }
            at = .number(scalar)
        } else if let text = pocket["at"] as? String, !text.isEmpty {
            at = .text(text)
        } else { return nil }
        return Self(identifier: identifier, at: at, fingerprint: fingerprint)
    }
}

struct PocketAnsweredNotification: Sendable {
    var identifier: String
    var title: String
    var talk: String?
    var identity: PocketNotificationIdentity? = nil
    var isAntigravity = false
}

struct PocketDeliveredNotification: Sendable {
    var identifier: String
    var identity: PocketNotificationIdentity?
}

enum PocketNotificationDelivery {
    @MainActor static func current() async -> [PocketDeliveredNotification] {
        let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
        return notifications.map {
            let request = $0.request
            return PocketDeliveredNotification(identifier: request.identifier,
                identity: PocketNotificationIdentity.parse(identifier: request.identifier, userInfo: request.content.userInfo))
        }
    }

    @MainActor static func removeIfCurrent(_ identity: PocketNotificationIdentity,
        delivered: @MainActor @Sendable () async -> [PocketDeliveredNotification],
        remove: @MainActor @Sendable (String) -> Void) async {
        let notifications = await delivered()
        let current = notifications.filter { $0.identifier == identity.identifier }
        // Retain an unidentifiable or newer notification. Keep the comparison
        // and removal on the same actor, without another await between them.
        guard !current.isEmpty, current.allSatisfy({ $0.identity == identity }) else { return }
        remove(identity.identifier)
    }
}

/// Parse the untyped system payload synchronously before crossing an actor boundary.
enum PocketNotificationAction: Sendable {
    case open(PocketNotification.Tap)
    case answer(PocketNotificationAnswer, PocketAnsweredNotification)
    case refuse(PocketAnsweredNotification)
    case ignore

    static func parse(actionIdentifier: String, categoryIdentifier: String, userInfo: [AnyHashable: Any], requestIdentifier: String, title: String) -> Self {
        if actionIdentifier == UNNotificationDefaultActionIdentifier { return .open(PocketNotification.tap(userInfo)) }
        if actionIdentifier == UNNotificationDismissActionIdentifier { return .ignore }
        if PocketNotificationAnswer.hasMismatchedTerminalTarget(userInfo) { return .open(PocketNotification.tap(userInfo)) }
        let pocket = userInfo["pocket"] as? [String: Any]
        let notification = PocketAnsweredNotification(identifier: requestIdentifier, title: title, talk: PocketNotification.talk(userInfo),
            identity: PocketNotificationIdentity.parse(identifier: requestIdentifier, userInfo: userInfo),
            isAntigravity: pocket?["agent"] as? String == "agy")
        guard notification.identity != nil,
              let answer = PocketNotificationAnswer.parse(actionIdentifier: actionIdentifier, categoryIdentifier: categoryIdentifier, userInfo: userInfo) else {
            return .refuse(notification)
        }
        return .answer(answer, notification)
    }
}

struct PocketNotificationFailure: Sendable {
    static let changed = "問いが変わっていたので送りませんでした。開いて確かめてください"
    static let busy = "別の操作の最中だったので送りませんでした。開いて確かめてください"
    static let unreachable = "PC につながらなかったので送れませんでした"
    static let other = "送れませんでした。開いて確かめてください"
    var notification: PocketAnsweredNotification
    var body: String

    func request(stub: Bool = PushStubFixture.active) -> UNNotificationRequest {
        request(detail: PushDetail.load(defaults: stub ? PushStubFixture.defaults : .standard))
    }

    func request(detail: PushDetail) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = detail == .none || notification.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "ポケット" : notification.title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = "pocket.waiting"
        var pocket = ["type": "answer-refused"]
        if let talk = notification.talk { pocket["talk"] = talk }
        content.userInfo = ["pocket": pocket]
        return UNNotificationRequest(identifier: "answer-refused:" + notification.identifier, content: content, trigger: nil)
    }

    static func message(for error: Error, afterPost: Bool) -> String {
        let refusal: (Int, String)?
        switch error {
        case NotificationAnswerError.unconfirmedKey: return Copy.answerKeyUnconfirmed
        case NotificationAnswerError.missingReceipt: return TalkAnswerCopy.submittedWaiting
        case TalkWriteError.uncertain, is DecodingError: return afterPost ? Copy.answerKeyUnconfirmed : other
        case TalkWriteError.response(let status, let code), TalkWriteError.serverResponse(let status, let code, _, _):
            refusal = (status, code)
        case ClientError.server(let status, let code, _, _, _): refusal = (status, code)
        case let error as URLError:
            // After POST, only a failed connection or lookup rules out delivery.
            switch error.code {
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return unreachable
            case .notConnectedToInternet where !afterPost: return unreachable
            default: return afterPost ? Copy.answerKeyUnconfirmed : other
            }
        default: refusal = nil
        }
        guard let (status, code) = refusal, status == 409 else { return other }
        if ["dialogChanged", "askChanged", "keyNotOffered", "pickerChanged"].contains(code) { return changed }
        return code == "askBusy" ? busy : other
    }
}

private enum NotificationAnswerError: Error { case unconfirmedKey, missingReceipt }

/// Has no screen/store dependency: a notification may wake the process before SwiftUI.
/// Claim the notification before awaiting, including across relaunches. An uncertain
/// response must never cause the same notification to send a second answer.
actor PocketNotificationActions {
    static let defaultTimeout: Duration = .seconds(25)
    private let defaults: UserDefaults
    private let base: @Sendable () -> String?
    private let session: URLSession?
    private let arguments: [String]
    private let timeout: Duration
    private let delivered: @MainActor @Sendable () async -> [PocketDeliveredNotification]
    private let remove: @MainActor @Sendable (String) -> Void
    private let notify: @MainActor @Sendable (PocketNotificationFailure) async -> Void
    private var handled: [PocketNotificationIdentity]
    private let logger = Logger(subsystem: "dev.miyazaki.pocket", category: "PushAnswer")

    init(defaultsSuiteName: String? = nil,
         base: @escaping @Sendable () -> String? = { PocketNotificationActions.savedBase() },
         session: URLSession? = nil, arguments: [String] = ProcessInfo.processInfo.arguments,
         timeout: Duration = PocketNotificationActions.defaultTimeout,
         delivered: @escaping @MainActor @Sendable () async -> [PocketDeliveredNotification] = { await PocketNotificationDelivery.current() },
         remove: @escaping @MainActor @Sendable (String) -> Void = {
             UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0])
         },
         notify: @escaping @MainActor @Sendable (PocketNotificationFailure) async -> Void = {
             try? await UNUserNotificationCenter.current().add($0.request())
         }) {
        let defaults = defaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.defaults = defaults; self.base = base; self.session = session; self.arguments = arguments
        self.timeout = timeout; self.delivered = delivered; self.remove = remove; self.notify = notify
        // Old entries contained only collapse IDs and cannot identify a question.
        let saved = defaults.data(forKey: "push.answerHandled.v2").flatMap { try? JSONDecoder().decode([PocketNotificationIdentity].self, from: $0) } ?? []
        handled = Array(saved.suffix(256))
    }

    nonisolated static func savedBase(defaults: UserDefaults = .standard) -> String? {
        if let machine = MachineStore.selected(defaults: defaults) { return machine.baseURL.absoluteString }
        // Match MachineStore's one-time migration without constructing its UI state.
        guard defaults.object(forKey: "pocket.machines") == nil,
              let legacy = defaults.string(forKey: "pocket.baseURL") else { return nil }
        return try? APIClient(base: legacy).baseURL.absoluteString
    }

    private func claim(_ identity: PocketNotificationIdentity?) -> Bool {
        guard let identity else { return true }
        guard !handled.contains(identity) else {
            logger.info("answer_ignored_duplicate")
            return false
        }
        handled.append(identity)
        handled = Array(handled.suffix(256))
        defaults.set(try? JSONEncoder().encode(handled), forKey: "push.answerHandled.v2")
        return true
    }

    func refuse(_ notification: PocketAnsweredNotification) async {
        guard claim(notification.identity) else { return }
        await notify(PocketNotificationFailure(notification: notification, body: PocketNotificationFailure.other))
        logger.info("answer_refused_invalid")
    }

    func respond(_ answer: PocketNotificationAnswer, notification: PocketAnsweredNotification) async {
        guard let identity = notification.identity else { await refuse(notification); return }
        guard claim(identity) else { return }
        let selectedBase = base()
        let deadline = ContinuousClock.now + timeout
        // The deadline also covers the question and CSRF reads, before any answer can reach the PC.
        let posted = OSAllocatedUnfairLock(initialState: false)
        do {
            guard let base = selectedBase else { throw URLError(.cannotConnectToHost) }
            let session = session, arguments = arguments
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await Self.send(answer, base: base, session: session, arguments: arguments,
                                        deadline: TalkReadDeadline(end: min(deadline, .now + .seconds(3)))) {
                        posted.withLock { $0 = true }
                    }
                }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            await PocketNotificationDelivery.removeIfCurrent(identity, delivered: delivered, remove: remove)
            logger.info("answer_sent")
        } catch {
            let unconfirmed = notification.isAntigravity
                && (error as? TalkWriteError) == .response(409, "keyNotConfirmed")
            let body = unconfirmed ? Copy.answerKeyUnconfirmed
                : PocketNotificationFailure.message(for: error, afterPost: posted.withLock { $0 })
            await notify(PocketNotificationFailure(notification: notification, body: body))
            logger.info("answer_refused")
            guard unconfirmed, let base = selectedBase, ContinuousClock.now < deadline else { return }

            // Recheck from the same PC. The notice can be opened even if either read fails.
            let reader = TalkReadClient(base: base, session: session ?? TalkSession.shared)
            let endpoint = "talk/\(answer.target)"
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    async let talk = try? reader.get(endpoint, as: TalkResponse.self, timeout: 3)
                    async let question = try? reader.get(endpoint + "/ask", as: TalkAskResponse.self, timeout: 3)
                    _ = await (talk, question)
                }
                group.addTask { _ = try? await Task.sleep(until: deadline, clock: .continuous) }
                _ = await group.next()
                group.cancelAll()
            }
        }
    }

    private static func permits(_ value: TalkAskResponse, for answer: PocketNotificationAnswer) -> Bool {
        guard value.permitsCardAnswer, value.fingerprint == answer.fingerprint,
              let ask = value.ask, case .option(_, let count) = answer.choice,
              ask.kind != "review", ask.multi_select != true, (ask.tabs?.count ?? 0) <= 1,
              ask.question?.isEmpty == false else { return false }
        if let expected = answer.requestID, value.answerRequestID != expected { return false }
        let choices = ask.visibleOptions.filter(TalkAsk.choosable)
        return choices.count == count && Set(choices.compactMap(\.index)) == Set(1...count)
    }

    @MainActor private static func send(_ answer: PocketNotificationAnswer, base: String, session: URLSession?,
                                        arguments: [String], deadline: TalkReadDeadline,
                                        willPost: @escaping @Sendable () -> Void) async throws {
        let client = TalkMutationClient(base: base, sessionID: answer.target, session: session, arguments: arguments)
        let room = TalkAnswerRoom.open(base: base, sessionID: answer.target, dry: client.dryRun)
        let version = room.version
        let busy = TalkWriteError.response(409, "askBusy")
        try Task.checkCancellation()
        guard deadline.live, room.allowsNotification(id: answer.requestID, fingerprint: answer.fingerprint) else { throw busy }
        switch answer.choice {
        case .key(let key):
            let lease = UUID().uuidString
            defer { room.releaseKey(lease) }
            let dialog = TalkDialog(keys: ["enter", "esc"], fingerprint: answer.fingerprint)
            let serial = room.readSerial, displayed = room.activeScreen
            let target = displayed?.activeKeyboardTarget
            guard displayed == nil || target != nil else { throw busy }
            let reply = try await client.performPicker(.dialogKey(key, dialog), deadline: deadline, beforePost: {
                guard deadline.live, room.version == version, room.readSerial == serial,
                      room.activeScreen === displayed, displayed?.activeKeyboardTarget == target,
                      !room.unansweredReview || key != "enter",
                      room.allowsNotification(id: answer.requestID, fingerprint: answer.fingerprint, key: lease),
                      room.claimKey(lease) else { return false }
                willPost()
                return true
            })
            guard reply.sent == true, reply.key == key else { throw NotificationAnswerError.unconfirmedKey }
        case .option(let index, _):
            let reader = TalkReadClient(base: base, session: client.session)
            let path = "talk/\(answer.target)/ask"
            let proof = TalkSelectionRead(room)
            proof.begin()
            let first: TalkAskResponse = try await reader.checked(path, deadline: deadline) {
                proof.current && room.version == version
            }
            guard deadline.live, proof.current else { throw busy }
            room.observe(first)
            guard permits(first, for: answer), let ask = first.ask,
                  room.version == version, room.refusal(for: first) == nil,
                  room.allowsNotification(id: first.answerRequestID, fingerprint: answer.fingerprint)
            else { throw TalkWriteError.response(409, "askChanged") }
            let id = first.answerRequestID
            let operation = TalkAnswerAttempt(questionKey: TalkAnswerCopy.questionKey(ask), requestID: id,
                                              step: id == nil ? nil : TalkAnswerAttempt.step(of: ask),
                                              originalFingerprint: answer.fingerprint)
            defer { room.finish(operation.id) }
            do {
                let result = try await client.perform(.ask(ask, answer.fingerprint, [index]), deadline: deadline, beforeSend: {
                    // A request ID or a refusal may first appear while waiting
                    // for a token. Verify even a completely unmarked first read.
                    @MainActor func ready() -> Bool {
                        guard deadline.live else { return false }
                        if room.posting == operation.id { return room.current(operation.id) }
                        return room.version == version
                            && room.allowsNotification(id: id, fingerprint: answer.fingerprint)
                    }
                    guard ready(), proof.current else { return false }
                    proof.begin()
                    guard let fresh: TalkAskResponse = try? await reader.checked(path, deadline: deadline, valid: {
                        proof.current && ready()
                    }), ready(), proof.current else { return false }
                    room.observe(fresh)
                    guard permits(fresh, for: answer), fresh.answerRequestID == id, room.refusal(for: fresh) == nil,
                          first.canAnswer != true || fresh.canAnswer == true,
                          let current = fresh.ask, TalkAnswerCopy.questionKey(current) == operation.questionKey,
                          ready(), room.posting == operation.id || room.begin(operation) else { return false }
                    willPost()
                    return true
                })
                guard result.result == "delivered" else { throw TalkWriteError.uncertain }
                guard result.confirmsAnswer(id) else { throw NotificationAnswerError.missingReceipt }
                guard room.current(operation.id) else { return }
                room.preventRepost(operation)
                room.replace(nil, matching: operation.id)
                room.awaiting = false
                room.notice = nil
            } catch {
                if room.posting == operation.id, room.current(operation.id) {
                    var held = operation
                    let failure = TalkAnswerCopy.failure(error)
                    held.permitsRetryAfterRead = failure.permitsRetryAfterRead
                    held.outcome = failure.permitsRetryAfterRead ? .rejected : .unconfirmed
                    held.message = failure.message
                    if case TalkWriteError.response(409, let code) = error,
                       code == "conversationUnavailable" || code == "stateUnavailable" {
                        held.refusedFingerprint = answer.fingerprint
                        room.needsPC = true
                    }
                    // A legacy notification has no receipt ID. Retain its prompt
                    // and fingerprint even after the weak room is released.
                    if case NotificationAnswerError.missingReceipt = error {
                        held.sentWithoutReceipt = true
                        held.message = TalkAnswerCopy.submittedWaiting
                        room.preventRepost(operation)
                    }
                    if case TalkWriteError.response(502, "askNotDelivered") = error, id != nil {
                        held.checksReceipt = true
                        held.receiptDeadline = Date().addingTimeInterval(30)
                        held.message = TalkAnswerCopy.unconfirmed
                    }
                    room.replace(held, matching: operation.id)
                    room.notice = held.message
                    room.finish(operation.id)
                    room.visible?.checkNotificationAnswer()
                }
                throw error
            }
        }
    }
}
