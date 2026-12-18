import Foundation
import UserNotifications

/// All push evidence stays in the existing in-process server. These options have
/// no effect without both explicit stub flags; no APNs registration is attempted.
enum PushStubFixture {
    static var active: Bool { PocketStub.active && TalkLaunch.argument("-PocketStubPush") == "YES" }
    static let tokenData = Data((0..<32).map { UInt8($0 % 16) })
    static var defaults: UserDefaults {
        UserDefaults(suiteName: "PocketPushUI." + (TalkLaunch.argument("-PocketEvidenceSuite") ?? "isolated"))!
    }
    static var configured: Bool { TalkLaunch.argument("-PocketStubPushConfigured") != "NO" }
    static var authorization: UNAuthorizationStatus {
        switch TalkLaunch.argument("-PocketStubPushPermission") {
        case "denied": .denied
        case "notDetermined": .notDetermined
        default: .authorized
        }
    }
    static func prepare() {
        guard active else { return }
        defaults.set(TalkLaunch.argument("-PocketStubPushEnabled") != "NO", forKey: "alerts.enabled")
        defaults.set(false, forKey: "push.showLabel")
        defaults.set(PushDeviceRequest.token(tokenData), forKey: "push.token")
    }
    static func answer(_ request: URLRequest) -> (Int, String, Double)? {
        guard active, let path = request.url?.path else { return nil }
        if path.hasSuffix("/api/push/status") {
            if TalkLaunch.argument("-PocketStubPushStatusUnavailable") == "YES" {
                return (503, #"{"error":"unavailable"}"#, 0)
            }
            let error = TalkLaunch.argument("-PocketStubPushLastError").map { "\"\($0)\"" } ?? "null"
            let delay = Double(TalkLaunch.argument("-PocketStubPushStatusDelay") ?? "0") ?? 0
            return (200, """
                {"configured":\(configured),"enabled":\(configured),"devices":1,"lastSentAt":null,"lastError":\(error)}
                """, delay)
        }
        if path.hasSuffix("/api/push/device") {
            let device = try? JSONDecoder().decode(PushDeviceRequest.self, from: body(request))
            return (200, """
                {"ok":true,"registered":\(device?.enabled == true),"configured":\(configured)}
                """, 0)
        }
        if path.hasSuffix("/api/push/test") {
            if !configured { return (409, #"{"ok":false,"error":"noConfig"}"#, 0) }
            if let error = TalkLaunch.argument("-PocketStubPushTestError") {
                return (502, "{\"ok\":false,\"error\":\"\(error)\",\"reason\":\"Forbidden\"}", 0)
            }
            return (200, #"{"ok":true,"status":200}"#, 0)
        }
        if path.hasSuffix("/api/talk/missing-push") {
            return (404, #"{"error":"sessionNotAllowed"}"#, 0)
        }
        return nil
    }
    private static func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
    @MainActor static func deliverTapIfRequested() {
        guard active, let shape = TalkLaunch.argument("-PocketStubPushTap") else { return }
        let info: [AnyHashable: Any]
        switch shape {
        case "legacy": info = ["talk": PocketStub.room]
        case "nested": info = ["pocket": ["talk": PocketStub.room, "type": "waiting"]]
        // codexAnswer's terminal is stubpty1; PocketStub.room is its tab ID.
        case "term": info = ["pocket": ["talk": "term:stubpty1", "type": "waiting"]]
        case "missing": info = ["pocket": ["talk": "missing-push", "type": "waiting"]]
        case "invalid": info = ["pocket": ["talk": "bad/path"]]
        default: info = ["pocket": ["type": "waiting-many", "sessions": ["sample-1", "sample-2"]]]
        }
        PocketAlertDelegate.shared.open(PocketNotification.tap(info))
    }
}
