import Foundation
import os
import Observation

/// Opt-in, offline transcript that appends one synthetic line every 300 ms.
enum TalkScrollStubFixture {
    static var active: Bool { PocketStub.active && TalkLaunch.argument("-PocketStubTalkStream") == "YES" }
    /// Opt-in: older pages wait for the button or the pull, as before 2026-12-12,
    /// so the evidence for those two placements still measures them.
    static var olderByHand: Bool { active && TalkLaunch.argument("-PocketStubTalkOlderByHand") == "YES" }

    static let reviewPages = TalkLaunch.measuring && active && TalkLaunch.argument("-PocketStubTalkPages") == "YES"
    private static let headings = active && TalkLaunch.argument("-PocketStubTalkHeadings") == "YES"
    static let reviewShort = reviewPages && TalkLaunch.argument("-PocketStubTalkShort") == "YES"

    // Measure the last, identical 20-message prepend at three retained sizes.
    // Use the existing table target near the top to keep the gesture comparable.
    static let longCount: Int? = {
        guard TalkLaunch.measuring, active,
              let count = Int(TalkLaunch.argument("-PocketStubTalkCount") ?? ""),
              [50, 500, 2000].contains(count) else { return nil }
        return count
    }()
    private static let withPictures = TalkLaunch.argument("-PocketStubTalkImage") == "YES"
    private static let delivered = OSAllocatedUnfairLock(initialState: (time: 0.0, pictures: 0))
    static var delivery: (time: Double, pictures: Int) { delivered.withLock { $0 } }

    private static func picturePath(_ cursor: Int) -> String {
        PocketStub.talkPicture.replacingOccurrences(of: "1234abcd", with: String(format: "%08x", cursor))
    }
    // Distinct original URLs exercise the real pixel cache. Reuse the stub's
    // 320 px PNG bytes for every file and keep the existing stub delay.
    static func picture(for url: URL) async -> Data? {
        guard let count = longCount, withPictures, url.path.hasSuffix("/api/file"),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
              let cursor = Int(path.dropLast(4).suffix(8), radix: 16),
              (1...count).contains(cursor), path == picturePath(cursor) else { return nil }
        try? await Task.sleep(for: .milliseconds(20))
        delivered.withLock { $0.pictures += 1 }
        return PocketStub.picture
    }

    private static func longPage(_ count: Int, older: Bool, incremental: Bool) -> (Int, String, Double) {
        let range = older ? 1...20 : 21...count
        // A background refresh may ask for "after" while the page is in
        // flight. The fixed-size workload has no concurrent new output.
        let events: [[String: Any]] = incremental ? [] : range.map { cursor in
            var message = event(cursor)
            if withPictures && cursor.isMultiple(of: 10), let text = message["text"] as? String {
                message["text"] = text + "\n" + picturePath(cursor)
            }
            return message
        }
        var response: [String: Any] = ["title": "サンプル企画", "agent": "claude", "status": "working",
            "canSend": true, "screenObserved": true, "source": "transcript", "atStart": older, "events": events]
        if !older { response["nextBefore"] = "21" }
        let body = String(decoding: try! JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        // With zero response delay the URL protocol hands off these bytes
        // synchronously. Include its handoff and JSON decoding in latency.
        if older { delivered.withLock { $0.time = ProcessInfo.processInfo.systemUptime } }
        return (200, body, 0)
    }

    private struct ReviewState { var olderRequested = false; var emittedAfterHistory = false }
    private static let reviewState = OSAllocatedUnfairLock(initialState: ReviewState())
    @MainActor @Observable final class MirrorAvailability { var unavailable = false }
    @MainActor private static let mirrorAvailability = MirrorAvailability()
    // A real in-flight Windows response can arrive after mirror policy takes over.
    // This opt-in fixture keeps that response pending while the UI taps the button.
    @MainActor static var mirrorState: (@MainActor () -> ConnectionState)? {
        guard active, TalkLaunch.argument("-PocketStubTalkMirror") == "YES" else { return nil }
        return { mirrorAvailability.unavailable ? .winServerDown : .winOK }
    }

    private static let metadataRevision = OSAllocatedUnfairLock(initialState: 0)

    static func seedCacheIfRequested() {
        guard active, TalkLaunch.argument("-PocketStubTalkCache") == "YES" else { return }
        let events = (41...100).map { cursor in
            TalkEvent(role: cursor.isMultiple(of: 5) ? "user" : "assistant",
                      ts: Date(timeIntervalSince1970: 1_799_000_000 + Double(cursor)).ISO8601Format(),
                      text: "サンプル企画の行 \(cursor)\nサンプル学院の資料を確認しています。", cursor: cursor)
        }
        TalkCache(base: PocketStub.base, sessionID: PocketStub.room).save(events)
    }

    static func answer(_ request: URLRequest) -> (Int, String, Double)? {
        guard active, request.httpMethod == nil || request.httpMethod == "GET",
              let url = request.url else { return nil }
        let mirror = TalkLaunch.argument("-PocketStubTalkMirror") == "YES"
        let short = TalkLaunch.argument("-PocketStubTalkShort") == "YES" || mirror
        let afterHistory = TalkLaunch.argument("-PocketStubTalkAfterHistory") == "YES"
        let path = url.path
        let quiet = TalkLaunch.argument("-PocketStubTalkQuiet") == "YES"
        if quiet && path.hasSuffix("/talk/\(PocketStub.room)/ask") {
            return (200, #"{"available":true,"ask":null,"fingerprint":null}"#, 20)
        }
        if quiet && path.hasSuffix("/api/reservations") {
            return (200, #"{"reservations":[]}"#, 20)
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func integer(_ name: String) -> Int? { query.first { $0.name == name }?.value.flatMap(Int.init) }
        var payload: [String: Any]
        let delay: Double
        if mirror && path.contains("/mirror/talk/") { return (404, #"{"error":"notMirrored"}"#, 20) }
        if path.hasSuffix("/talk/\(PocketStub.room)/wait") {
            if mirror {
                Task { @MainActor in mirrorAvailability.unavailable = true }
                payload = ["events": [event(4)], "changed": true,
                           "pane": ["status": "working", "canSend": true, "screenObserved": true]]
                return (200, String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self), 20)
            }
            if afterHistory {
                let emit = reviewState.withLock { state in
                    guard state.olderRequested, !state.emittedAfterHistory else { return false }
                    state.emittedAfterHistory = true; return true
                }
                payload = ["events": emit ? [event(101)] : [], "changed": emit, "retryAfterMs": 300,
                           "pane": ["status": "working", "canSend": true, "screenObserved": true]]
                return (200, String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self), emit ? 0.6 : 0.3)
            }
            if TalkLaunch.argument("-PocketStubTalkMetadataOnly") == "YES" {
                let count = metadataRevision.withLock { $0 += 1; return $0 }
                let value: [String: Any] = ["events": [], "changed": false, "retryAfterMs": 300,
                    "pane": ["status": "working", "canSend": true, "screenObserved": true],
                    "activity": ["state": "working", "turnStartedAt": "2026-11-07T00:00:00Z",
                                 "toolCount": count, "source": "synthetic"]]
                return (200, String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self), 0.3)
            }
            if TalkLaunch.argument("-PocketStubTalkStreamStopped") == "YES" {
                return (200, #"{"events":[],"changed":false,"pane":{"status":"idle","canSend":true,"screenObserved":true}}"#, (quiet || longCount != nil) ? 20 : 3)
            }
            let cursor = max(100, integer("cursor") ?? 100) + 1
            payload = ["events": [event(cursor)], "changed": true,
                       "pane": ["status": "working", "canSend": true, "screenObserved": true]]
            // Explicit pacing for gesture-driven card follow evidence; normal streams stay 300ms.
            delay = max(0.3, min(3, Double(TalkLaunch.argument("-PocketStubTalkInterval") ?? "") ?? 0.3))
        } else if path.hasSuffix("/talk/\(PocketStub.room)") {
            let before = integer("before")
            if let count = longCount {
                return longPage(count, older: before != nil, incremental: integer("after") != nil)
            }
            // Opt-in: the older lines come as two pages (21-40, then 1-20) instead of one.
            let pages = TalkLaunch.argument("-PocketStubTalkPages") == "YES"
            let retry = short && pages && !mirror
            let middle = pages && (before ?? 0) > 21
            let range: ClosedRange<Int>
            if let before {
                range = middle ? 21...(before - 1) : (pages ? 1...max(1, before - 1) : 1...40)
                let first = reviewState.withLock { state in
                    defer { state.olderRequested = true }
                    return !state.olderRequested
                }
                if retry && first { return (500, "{}", 5) }
            } else if let after = integer("after") { let next = max(101, after + 1); range = next...next }
            else { range = retry ? 21...23 : (short ? 1...3 : 41...100) }
            payload = ["title": "サンプル学院のサンプル会話", "agent": "claude", "status": "working",
                       "canSend": true, "screenObserved": true, "source": "transcript",
                       "atStart": (before != nil && !middle) || (short && !mirror && !retry), "events": range.map(event)]
            if before == nil && (!short || mirror) { payload["nextBefore"] = mirror ? "1" : "41" }
            if middle || (retry && before == nil && integer("after") == nil) { payload["nextBefore"] = "21" }
            delay = before != nil && TalkLaunch.argument("-PocketStubFling") == "YES" ? 0.08 : 0.02
        } else { return nil }
        return (200, String(decoding: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self), delay)
    }

    private static func event(_ cursor: Int) -> [String: Any] {
        let text: String
        if headings, cursor == 41 || cursor == 43 {
            let answer = cursor == 41 ? "A" : "B"
            text = "# 返答 \(answer) の概要\n\nサンプル企画の行 \(cursor)\n\n## 返答 \(answer) の詳細\n\n資料を確認しています。"
        } else if cursor == 43 && TalkLaunch.argument("-PocketStubTalkEvidence") == "YES" {
            text = "# サンプル学院の計測表\n\n| 項目 | 数 |\n| --- | --- |\n| サンプル企画 | 43 |"
        } else { text = "サンプル企画の行 \(cursor)\nサンプル学院の資料を確認しています。" }
        return ["role": cursor.isMultiple(of: 5) ? "user" : "assistant",
         "ts": Date(timeIntervalSince1970: 1_799_000_000 + Double(cursor)).ISO8601Format(),
         "text": text, "cursor": cursor]
    }
}
