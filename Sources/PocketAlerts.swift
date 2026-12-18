import Foundation
import Observation
import UIKit
import UserNotifications
import os

// APNs delivers waits even while the app is closed. Local notifications remain
// a fallback until this device is registered with a configured push server.
@MainActor final class PocketAlerts {
    static let shared = PocketAlerts(defaults: PushStubFixture.active ? PushStubFixture.defaults : .standard,
                                           center: PushStubFixture.active ? nil : .current())
    static let category = "pocket.waiting"
    private(set) var allowed = false
    var remoteAvailable = false
    private var announced: [String: Double] = [:]
    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter?
    private let schedule: @MainActor (UNNotificationRequest) -> Void
    private let badge: @MainActor (Int) -> Void
    var enabled: Bool {
        get { defaults.object(forKey: "alerts.enabled") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "alerts.enabled") }
    }
    init(defaults: UserDefaults = .standard, center: UNUserNotificationCenter? = .current(),
         schedule: (@MainActor (UNNotificationRequest) -> Void)? = nil,
         badge: (@MainActor (Int) -> Void)? = nil) {
        self.defaults = defaults; self.center = center
        self.schedule = schedule ?? { center?.add($0) }
        self.badge = badge ?? { center?.setBadgeCount($0) }
    }
    func updateAuthorization(_ status: UNAuthorizationStatus) { allowed = PushCopy.permitted(status) }
    // Even at full detail, mask the preview as the list does.
    nonisolated static func body(_ entry: SituationEntry, preview: String) -> String {
        let value = SessionPreview.mask(preview).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(120)))
    }
    nonisolated static func identifier(_ entry: SituationEntry) -> String { "waiting:" + entry.id }
    // Only rooms that are waiting for an answer, and only once per turn: the same
    // room speaking again later is a new time, so it is raised again.
    func fresh(_ entry: SituationEntry) -> Bool {
        guard let time = Situation.situationTime(entry.tab) else { return false }
        guard let last = announced[entry.id] else { return true }
        return time > last
    }
    func raise(_ entries: [SituationEntry], lines: [String: PreviewLine], badge: Int) {
        guard enabled, allowed else { return }
        setBadge(badge)
        guard !remoteAvailable else { return }
        for entry in entries where fresh(entry) {
            announced[entry.id] = Situation.situationTime(entry.tab) ?? Date().timeIntervalSince1970 * 1000
            let content = UNMutableNotificationContent()
            let detail = PushDetail.load(defaults: defaults)
            content.title = detail == .none ? "ポケット" : Situation.displayTitle(Situation.firstNonempty(entry.tab.title, entry.tab.label))
            content.body = detail == .full ? Self.body(entry, preview: SessionPreview.text(
                tab: entry.tab, lines: lines, workspace: entry.workspaceName)) : "返事待ち"
            content.sound = .default
            content.categoryIdentifier = Self.category
            if case .talk? = Destination.tab(entry.tab), let key = SessionPreview.key(entry.tab) {
                content.userInfo = ["talk": key]
            }
            schedule(UNNotificationRequest(identifier: Self.identifier(entry), content: content, trigger: nil))
        }
    }
    func setBadge(_ count: Int) { badge(max(0, count)) }
    // Opening the app is the reader catching up: clear what is already seen.
    func clearDelivered() {
        center?.removeAllDeliveredNotifications()
        setBadge(0)
    }
    // While a room is open on screen it does not need to announce itself.
    func silence(_ talk: String) { announced["open:" + talk] = 0 }
}
enum PocketNotification {
    enum Tap: Equatable, Sendable { case test, open(String?) }
    static func tap(_ userInfo: [AnyHashable: Any]) -> Tap {
        let pocket = userInfo["pocket"] as? [String: Any]
        return pocket?["type"] as? String == "test" ? .test : .open(talk(userInfo))
    }
    // A present but invalid nested key must not select an unrelated legacy talk.
    static func talk(_ userInfo: [AnyHashable: Any]) -> String? {
        let pocket = userInfo["pocket"] as? [String: Any]
        guard let key = (pocket?["talk"] ?? userInfo["talk"]) as? String else { return nil }
        // SessionPreview.key uses term:<id> when there is no Claude conversation ID.
        // Codex and Antigravity talks open on that terminal ID.
        let talk = key.hasPrefix("term:") ? String(key.dropFirst(5)) : key
        guard Destination.validID(talk) else { return nil }
        return talk
    }
    static func presentation(_ userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        if (userInfo["pocket"] as? [String: Any])?["type"] as? String == "answer-refused" { return [.banner, .sound] }
        return tap(userInfo) == .test ? [.banner, .sound] : [.badge]
    }
    @MainActor static func destination(talk: String?, read: @MainActor (String) async throws -> Void) async -> DeepLink {
        guard let talk, Destination.validID(talk) else { return .home }
        do { try await read(talk) }
        catch ClientError.http(404) { return .home }
        catch ClientError.server(404, _, _, _, _) { return .home }
        catch { /* Transient failures still open the cached talk and its connection band. */ }
        return .talk(talk)
    }
}

/// Owns only the notification probe; any later navigation intent cancels it.
@MainActor @Observable final class PocketNotificationNavigation {
    private(set) var probing = false
    private var deadline: Task<Void, Never>?
    private var generation = 0
    private var task: Task<Void, Never>?

    func cancel() {
        generation &+= 1
        task?.cancel(); task = nil
        deadline?.cancel(); deadline = nil; probing = false
    }

    @discardableResult func open(talk: String?, read: @escaping @MainActor (String) async throws -> Void,
                                navigate: @escaping @MainActor (DeepLink) -> Void) -> Task<Void, Never> {
        cancel()
        let current = generation
        if let talk, Destination.validID(talk) {
            probing = true
            // A stalled read need not finish cancellation before cached history can open.
            deadline = Task {
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                guard current == generation else { return }
                self.cancel()
                navigate(.talk(talk))
            }
        }
        let task = Task {
            let link = await PocketNotification.destination(talk: talk, read: read)
            guard !Task.isCancelled, current == generation else { return }
            deadline?.cancel(); deadline = nil; probing = false
            self.task = nil
            navigate(link)
        }
        self.task = task
        return task
    }
}

/// Runs a system completion handler at most once, whichever caller comes first.
@MainActor private final class CompletionOnce {
    private var body: (@Sendable () -> Void)?
    init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    func run() {
        let body = self.body
        self.body = nil
        body?()
    }
}

final class PocketAlertDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let actions: PocketNotificationActions
    private let logger = Logger(subsystem: "dev.miyazaki.pocket", category: "PushAnswer")
    override init() {
        actions = PocketNotificationActions(base: {
            #if targetEnvironment(simulator)
            if PushStubFixture.active, TalkLaunch.argument("-PocketStubAgy") == "YES",
               TalkLaunch.argument("-PocketStubAgyNotificationAnswer") == "YES" {
                return PocketStub.base
            }
            #endif
            return PocketNotificationActions.savedBase()
        })
        super.init()
    }
    init(actions: PocketNotificationActions) { self.actions = actions; super.init() }
    @MainActor static let shared = PocketAlertDelegate()
    @MainActor private var pendingTalk: String?
    @MainActor private var hasPendingTap = false
    @MainActor var onOpen: (@MainActor (String?) -> Void)? {
        didSet { if onOpen != nil, hasPendingTap { open(talk: pendingTalk) } }
    }
    @MainActor func open(_ tap: PocketNotification.Tap) {
        guard case .open(let talk) = tap else { return }
        open(talk: talk)
    }
    @MainActor func open(talk: String?) {
        guard let onOpen else { pendingTalk = talk; hasPendingTap = true; return }
        pendingTalk = nil; hasPendingTap = false
        onOpen(talk)
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                               didReceive response: UNNotificationResponse,
                               withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let request = response.notification.request
        let action = PocketNotificationAction.parse(actionIdentifier: response.actionIdentifier, categoryIdentifier: request.content.categoryIdentifier,
                                                    userInfo: request.content.userInfo,
                                                    requestIdentifier: request.identifier, title: request.content.title)
        Task { @MainActor in
            // UIKit can update its scene snapshot in this completion.
            await finish(action, completion: completionHandler)
        }
    }
    /// Apple gives a notification action about 30 s without publishing the number.
    /// An answer may spend its 25 s send budget and then post a failure notice, so
    /// the completion goes back by this cap even if that last step has not returned.
    nonisolated static let completionCap: Duration = .seconds(28)
    @MainActor func finish(_ action: PocketNotificationAction, cap: Duration = PocketAlertDelegate.completionCap,
                           completion: @escaping @Sendable () -> Void) async {
        let once = CompletionOnce(completion)
        let timer = Task { @MainActor in
            try? await Task.sleep(for: cap)
            if !Task.isCancelled { once.run() }
        }
        await handle(action)
        timer.cancel()
        once.run()
    }
    func handle(_ action: PocketNotificationAction) async {
        switch action {
        case .open(let tap): await open(tap)
        case .answer(let answer, let notification): await actions.respond(answer, notification: notification)
        case .refuse(let notification): await actions.refuse(notification)
        case .ignore:
            logger.info("notification_dismissed")
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let presentation = PocketNotification.presentation(notification.request.content.userInfo)
        Task { @MainActor in
            completionHandler(presentation)
        }
    }
}
