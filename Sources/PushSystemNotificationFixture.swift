#if targetEnvironment(simulator)
import Foundation
import UserNotifications
import os

/// Schedules a real system notification for UI tests without registering for APNs.
@MainActor enum PushSystemNotificationFixture {
    enum Shape: String { case waiting, approve, choice2, choice3, answerRefused = "answer-refused" }
    private static let logger = Logger(subsystem: "dev.miyazaki.pocket", category: "PushSystemNotificationFixture")

    static func scheduleIfRequested() {
        guard PushStubFixture.active,
              let name = TalkLaunch.argument("-PocketSystemNotification"), let shape = Shape(rawValue: name),
              let title = TalkLaunch.argument("-PocketSystemNotificationTitle"),
              let seconds = TalkLaunch.argument("-PocketSystemNotificationDelay").flatMap(Double.init),
              (1...30).contains(seconds) else { return }
        if TalkLaunch.argument("-PocketSystemNotificationCold") == "YES" {
            // A SpringBoard cold launch does not have the stub's launch arguments.
            let defaults = UserDefaults.standard
            guard PocketNotificationActions.savedBase(defaults: defaults) == nil,
                  defaults.string(forKey: HarnessEndpoint.key) == nil,
                  defaults.data(forKey: "push.registrations") == nil,
                  !defaults.bool(forKey: "alerts.enabled"),
                  !defaults.bool(forKey: "pocket.metrics.send") else {
                logger.error("Cold notification tests require an unpaired simulator")
                return
            }
        }
        let talk = TalkLaunch.argument("-PocketSystemNotificationTalk")
        let agy = TalkLaunch.argument("-PocketStubAgy") == "YES"
        Task {
            do {
                let center = UNUserNotificationCenter.current()
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else {
                    logger.error("System notification permission denied")
                    return
                }
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
                try await center.add(UNNotificationRequest(identifier: title,
                    content: content(shape: shape, title: title, talk: talk, agy: agy), trigger: trigger))
                logger.notice("Scheduled \(title, privacy: .public)")
            } catch {
                logger.error("Could not schedule system notification: \(String(describing: error), privacy: .public)")
            }
        }
    }

    static func content(shape: Shape, title: String, talk: String?, agy: Bool, now: Date = .now) -> UNNotificationContent {
        if shape == .answerRefused {
            let notification = PocketAnsweredNotification(identifier: title, title: title, talk: talk)
            return PocketNotificationFailure(notification: notification, body: PocketNotificationFailure.changed)
                .request().content
        }

        let target = agy ? AntigravityStubFixture.terminalID : "stubpty1"
        let fingerprint = agy ? AntigravityStubFixture.fingerprint : String(repeating: "a", count: 64)
        var pocket: [String: Any] = ["v": 1, "type": "waiting", "session": target,
            "kind": shape == .approve ? "approval" : "input",
            "at": Int(now.timeIntervalSince1970 * 1000)]
        pocket["talk"] = talk ?? (agy ? "term:" + target : nil)
        if agy { pocket["agent"] = "agy" }
        switch shape {
        case .approve:
            pocket["answer"] = ["via": "key", "target": target, "fingerprint": fingerprint,
                                "yes": "enter", "no": "esc"]
        case .choice2, .choice3:
            pocket["answer"] = ["via": "ask", "target": target, "fingerprint": fingerprint,
                                "count": shape == .choice2 ? 2 : 3]
        case .waiting, .answerRefused:
            break
        }

        let content = UNMutableNotificationContent()
        content.title = title
        if agy {
            switch shape {
            case .approve:
                content.subtitle = "承認を待っています"
                content.body = AntigravityStubFixture.question.replacingOccurrences(of: "\n", with: " ")
            case .choice2:
                content.subtitle = "質問に答えを待っています"
                content.body = AntigravityStubFixture.colorQuestion + "\n1) (Recommended) Red  2) Blue"
            default:
                content.subtitle = "承認か質問で止まっています"
                content.body = content.subtitle
            }
        } else {
            content.body = "Open this Pocket test notification."
        }
        content.sound = .default
        content.badge = 1
        content.threadIdentifier = "pocket.waiting"
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "pocket." + shape.rawValue
        content.userInfo = ["pocket": pocket]
        return content
    }
}
#endif
