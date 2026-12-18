import Foundation
import Observation
import UIKit
import UserNotifications

enum PushCopy {
    static let explanation = "Claude Code や Codex が承認か質問で止まったときに、アプリを閉じていても iPhone に知らせます。ターンが終わっただけのときは鳴らしません。"
    static let detailExplanation = "中身は Apple の通知サーバを通ります。ロック画面に出したくないときは iPhone の 設定 → 通知 → プレビューを表示 で『ロックされていないとき』にします"
    static let testSent = "送りました。数秒で届きます"
    static func testFailed(_ reason: String) -> String { "送れませんでした（\(reason)）" }

    static func permitted(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        case .denied, .notDetermined: false
        @unknown default: false
        }
    }
    static func permission(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized, .provisional, .ephemeral: "許可済み"
        case .denied: "許可していません"
        case .notDetermined: "まだ聞いていません"
        @unknown default: "許可していません"
        }
    }
    static func lastFailure(_ error: String?) -> String? {
        guard let error, error != "noConfig" else { return nil }
        return "直近の送信が失敗しています（\(error)）"
    }
    static func server(_ configured: Bool?, checking: Bool = false) -> String {
        if checking { return "確認しています" }
        return switch configured {
        case true: "準備できています"
        case false: "鍵がまだありません"
        case nil: "確認できません"
        }
    }
}

enum PushDetail: String, CaseIterable, Sendable {
    case none, label, full

    var title: String {
        switch self {
        case .none: "出さない"
        case .label: "席の名前だけ"
        case .full: "席の名前・問いの中身・答えるボタン"
        }
    }

    static func load(defaults: UserDefaults) -> Self {
        if let raw = defaults.string(forKey: "push.detail"), let saved = Self(rawValue: raw) { return saved }
        // The new key is also the migration marker. Both legacy Boolean values
        // move to full once; later explicit none/label choices survive relaunches.
        defaults.set(Self.full.rawValue, forKey: "push.detail")
        return .full
    }
}

@MainActor @Observable final class PushRegistration {
    static let shared: PushRegistration = {
        guard PushStubFixture.active else { return PushRegistration() }
        return PushRegistration(defaults: PushStubFixture.defaults,
            readAuthorization: { PushStubFixture.authorization }, requestAuthorization: {},
            register: { Task { await PushRegistration.shared.didRegister(deviceToken: PushStubFixture.tokenData) } })
    }()
    private(set) var enabled: Bool
    private(set) var detail: PushDetail
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private(set) var configured: Bool?
    private(set) var status: PushStatus?
    private(set) var checkingStatus = true
    private(set) var registered = false
    private(set) var registrationError: String?
    private(set) var settingsNotice: String?
    var settingsPending: Bool { settingsNotice != nil }
    private(set) var testMessage: String?
    private(set) var sendingTest = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let alerts: PocketAlerts
    @ObservationIgnored private let session: URLSession?
    @ObservationIgnored private let environment: PushEnvironment
    @ObservationIgnored private let bundleID: String
    @ObservationIgnored private let build: String
    @ObservationIgnored private let readAuthorization: @MainActor () async -> UNAuthorizationStatus
    @ObservationIgnored private let requestAuthorization: @MainActor () async -> Void
    @ObservationIgnored private let register: @MainActor () -> Void
    // Persist successful destinations, including older tokens, until each removal succeeds.
    private struct Record: Codable, Equatable {
        var base: String
        var device: PushDeviceRequest
        // An unacknowledged change or removal may have reached this PC.
        var changeUnconfirmed: Bool?
        func sameDevice(as other: Record) -> Bool { base == other.base && device.token == other.device.token }
    }
    @ObservationIgnored private var records: [Record]
    @ObservationIgnored private var submitted: [Record] = []
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var freshToken: String?
    @ObservationIgnored private var base: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var changingRevision: Int?
    @ObservationIgnored private var statusSequence = 0
    @ObservationIgnored private var updateTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, alerts: PocketAlerts? = nil, session: URLSession? = nil,
         environment: PushEnvironment = .current,
         bundleID: String = Bundle.main.bundleIdentifier ?? "dev.miyazaki.pocket",
         build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
         readAuthorization: @escaping @MainActor () async -> UNAuthorizationStatus = {
             await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
         },
         requestAuthorization: @escaping @MainActor () async -> Void = {
             _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
         },
         register: @escaping @MainActor () -> Void = { UIApplication.shared.registerForRemoteNotifications() }) {
        self.defaults = defaults; self.alerts = alerts ?? .shared; self.session = session
        self.environment = environment; self.bundleID = bundleID; self.build = PushDeviceRequest.sanitizedBuild(build)
        self.readAuthorization = readAuthorization; self.requestAuthorization = requestAuthorization; self.register = register
        enabled = defaults.bool(forKey: "alerts.enabled")
        detail = PushDetail.load(defaults: defaults)
        token = defaults.string(forKey: "push.token").flatMap { PushDeviceRequest.validToken($0) ? $0 : nil }
        records = defaults.data(forKey: "push.registrations").flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
        records = records.filter {
            $0.device.enabled && PushDeviceRequest.validToken($0.device.token)
                && (try? APIClient(base: $0.base).baseURL.absoluteString) == $0.base
        }
    }

    // A different PC must never inherit the previous PC's successful registration.
    private func configure(base candidate: String) {
        let normalized = try? APIClient(base: candidate).baseURL.absoluteString
        guard normalized != base else { return }
        base = normalized; revision &+= 1
        statusSequence &+= 1
        status = nil; configured = nil; checkingStatus = true; testMessage = nil; registrationError = nil
        updateAvailability()
    }

    /// Runs on every foreground entry, also retrying a disable made while offline.
    func activate(base: String) async {
        submitted.removeAll()
        configure(base: base)
        let current = revision
        await authorizeAndRegister(ask: enabled)
        guard current == revision, !Task.isCancelled, enabled, PushCopy.permitted(authorization),
              acknowledgedRecord != nil, configured == nil, let activeBase = self.base else { return }
        // An acknowledged token can remain usable while APNs refresh is pending/fails,
        // or when revisiting a server whose identical POST was already sent this launch.
        await refresh(base: activeBase)
    }

    /// Settings reads actual iOS permission and server readiness on every visit/foreground.
    func refresh(base: String) async {
        configure(base: base)
        statusSequence &+= 1
        let sequence = statusSequence
        checkingStatus = true
        defer { if sequence == statusSequence { checkingStatus = false } }
        let permission = await readAuthorization()
        guard sequence == statusSequence, !Task.isCancelled else { return }
        applyAuthorization(permission)
        guard let base = self.base else { configured = nil; updateAvailability(); return }
        do {
            let status = try await PushClient(base: base, session: session).status()
            guard sequence == statusSequence, !Task.isCancelled else { return }
            self.status = status; configured = status.configured
        } catch {
            guard sequence == statusSequence, !Task.isCancelled else { return }
            status = nil; configured = nil
        }
        updateAvailability()
    }

    func setEnabled(_ value: Bool) async {
        enabled = value; defaults.set(value, forKey: "alerts.enabled"); alerts.enabled = value
        if !value { alerts.setBadge(0) }
        await applySettings(disabling: !value)
    }

    func setDetail(_ value: PushDetail) async {
        detail = value; defaults.set(value.rawValue, forKey: "push.detail")
        await applySettings(disabling: false)
    }

    private func applySettings(disabling: Bool) async {
        revision &+= 1; testMessage = nil
        let current = revision
        changingRevision = current
        updateAvailability()
        if disabling { await updateDevice() }
        else { await authorizeAndRegister(ask: enabled) }
        guard changingRevision == current else { return }
        changingRevision = nil
        updateAvailability()
    }

    func retrySettings() async {
        await authorizeAndRegister(ask: false)
    }

    private func authorizeAndRegister(ask: Bool) async {
        let current = revision
        var permission = await readAuthorization()
        guard current == revision else { return }
        if ask, permission == .notDetermined {
            await requestAuthorization()
            permission = await readAuthorization()
            guard current == revision else { return }
        }
        applyAuthorization(permission)
        if enabled, PushCopy.permitted(permission) { register() }
        await updateDevice()
    }

    private func applyAuthorization(_ permission: UNAuthorizationStatus) {
        authorization = permission
        alerts.updateAuthorization(permission)
        updateAvailability()
    }

    func didRegister(deviceToken: Data) async {
        let value = PushDeviceRequest.token(deviceToken)
        guard PushDeviceRequest.validToken(value) else { didFailRegistration(); return }
        token = value; freshToken = value; defaults.set(value, forKey: "push.token")
        updateAvailability()
        await updateDevice()
    }

    func didFailRegistration() {
        registrationError = "apnsRegistrationFailed"
        // An APNs refresh failure does not revoke an acknowledged server registration.
        updateAvailability()
    }

    private var acknowledgedRecord: Record? {
        records.first {
            $0.base == base && $0.device.token == token && $0.device.environment == environment && $0.device.bundleId == bundleID
        }
    }

    private func updateAvailability() {
        let acknowledged = acknowledgedRecord
        let allowed = enabled && PushCopy.permitted(authorization)
        // A previous detail may still arrive. Avoid duplicating it with a local alert.
        alerts.remoteAvailable = allowed && acknowledged != nil && configured == true
        registered = allowed && acknowledged?.device.detail == detail.rawValue

        // Keep the notice stable while the change initiated by the picker or toggle is in flight.
        guard changingRevision != revision else { return }
        let removing = !enabled || authorization == .denied
        let hasPrevious = removing ? !records.isEmpty : allowed && acknowledged != nil && !registered
        if hasPrevious {
            settingsNotice = "PC に未反映です。以前の内容で届くことがあります。"
        } else if registered {
            settingsNotice = acknowledged?.changeUnconfirmed == true ? "PC に未反映です。" : nil
        } else if registrationError == "apnsRegistrationFailed" {
            settingsNotice = allowed ? "通知を登録できませんでした。" : nil
        } else if registrationError != nil && (removing || (allowed && base != nil)) {
            settingsNotice = removing ? "PC に未反映です。" : "PC に登録できていません。"
        } else {
            settingsNotice = nil
        }
    }

    private func markUnconfirmedChange(_ attempt: Record) {
        guard let index = records.firstIndex(where: { $0.sameDevice(as: attempt) }),
              !attempt.device.enabled || records[index].device.detail != attempt.device.detail,
              records[index].changeUnconfirmed != true else { return }
        records[index].changeUnconfirmed = true
        saveRecords()
    }

    private func saveRecords() {
        defaults.set(try? JSONEncoder().encode(records), forKey: "push.registrations")
    }

    /// Evaluate current intent after earlier POSTs finish. A late enable is recorded
    /// even after off, so the queued removal also reaches that server.
    private func updateDevice() async {
        let previous = updateTask
        let task = Task {
            await previous?.value
            await reconcileDevice()
        }
        updateTask = task
        await task.value
    }

    private func reconcileDevice() async {
        if !enabled || authorization == .denied {
            await removeDevices()
            return
        }
        // An early callback can precede the first permission read. Unknown is not off.
        guard PushCopy.permitted(authorization) else { return }
        // A token restored from a backup must never enable this phone's registration.
        guard let base, let token = freshToken else { return }
        let body = PushDeviceRequest(token: token, environment: environment, bundleId: bundleID, build: build,
                                     enabled: true, detail: detail.rawValue)
        let record = Record(base: base, device: body)
        guard !submitted.contains(record) else { return }
        // An unacknowledged change may have landed, even if the user switches back.
        submitted.removeAll { $0.sameDevice(as: record) }
        do {
            let result = try await PushClient(base: base, session: session).device(body)
            if result.registered {
                records.removeAll { $0.sameDevice(as: record) }; records.append(record); saveRecords()
                submitted.append(record)
            }
            if self.base == base { configured = result.configured; registrationError = nil }
        } catch {
            markUnconfirmedChange(record)
            if self.base == base { registrationError = PushError.code(error) }
        }
        updateAvailability()
    }

    private func removeDevices() async {
        var removals = records
        if let base, let token, !records.contains(where: { $0.base == base && $0.device.token == token }) {
            let body = PushDeviceRequest(token: token, environment: environment, bundleId: bundleID, build: build,
                                         enabled: false, detail: detail.rawValue)
            removals.append(Record(base: base, device: body))
        }
        var failure: String?
        for record in removals {
            var body = record.device; body.enabled = false
            // A failed removal can have reached the server. A later enable must POST again.
            submitted.removeAll { $0.sameDevice(as: record) }
            do {
                _ = try await PushClient(base: record.base, session: session).device(body)
                forget(record)
            } catch PushError.http(404, _) {
                forget(record)
            } catch {
                markUnconfirmedChange(Record(base: record.base, device: body))
                failure = PushError.code(error)
            }
        }
        registrationError = failure
        updateAvailability()
    }

    private func forget(_ record: Record) {
        records.removeAll { $0.sameDevice(as: record) }
        saveRecords()
    }

    func sendTest() async {
        guard !sendingTest else { return }
        sendingTest = true; testMessage = nil
        let current = revision
        defer { sendingTest = false }
        do {
            guard enabled else { throw PushError.code("notificationsDisabled") }
            guard PushCopy.permitted(authorization) else { throw PushError.code("permissionDenied") }
            guard let base, let token else { throw PushError.code(registrationError ?? "noToken") }
            try await PushClient(base: base, session: session).test(token: token)
            guard current == revision else { return }
            testMessage = PushCopy.testSent
        } catch {
            guard current == revision else { return }
            testMessage = PushCopy.testFailed(PushError.code(error))
        }
    }
}

// Retain the orientation delegate/adaptor. Install notifications before SwiftUI appears,
// so a cold-launch tap can wait for the root's navigation handler.
extension DeskAppDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = PocketAlertDelegate.shared
        UNUserNotificationCenter.current().setNotificationCategories(PocketNotificationCategories.make())
        PushStubFixture.deliverTapIfRequested()
        #if targetEnvironment(simulator)
        PushSystemNotificationFixture.scheduleIfRequested()
        #endif
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await PushRegistration.shared.didRegister(deviceToken: deviceToken) }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushRegistration.shared.didFailRegistration()
    }
}
