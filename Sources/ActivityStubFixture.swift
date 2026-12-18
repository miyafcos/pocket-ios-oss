import Foundation
import os

/// Immutable 19:58 API bodies; the fixture never addresses a live server.
enum ActivityStubFixture {
    static let data = Data(#"{"now":1700000000000,"overview":{"workspaces":[]},"lines":{},"activity":{"events":[],"hasMore":false,"generatedAt":"2023-11-14T22:13:20Z"},"talks":{}}"#.utf8)
    #if DEBUG
    // Reuse sample titles and previews, with stable timing and both kinds of attention.
    private static let density = TalkLaunch.evidenceFlag("-PocketStubActivityDensity")
    private static func densityBodies() -> [String: Data] {
        let items = [
            ("教材制作の総監督", ""), ("mycmux の母艦", ""), ("画面の視認性改善", ""),
            ("ペイン再配置", ""), ("配置の候補", ""),
            ("認知時間とメモリ", "投稿したら教えてください。"),
            ("プロジェクトの起動", "段 2 の A・B1・B2 を実行し、確かめました。B3 は調べて計画にしたので、ア〜エから選んでください。"),
            ("ペインを閉じる処理", "実機Dの結果では、最後のペイン保護、名前変更30ケース、前後比較が成功しています。現在は終了呼び出しの計測を修正した5ケースの順番待ちです。待機中に、元の失敗記録を残したまま受入結果を集計できる形へ整えます。"),
            ("セッションの階層関係", "HTML を作り直しました。1 枚目に全体図を置き、ワークスペースごとの枠の中に席を箱で並べて、親子の関係は線でつないであります。状態は記号 (● 作業中・○ 応答待ち) で、母艦は太い枠、記録が食い違っている席は橙の枠で示しました。"),
            ("表示が固まる不具合", "クラウドの結果待ちに使う手順を整えています。"),
            ("切り離しと戻し", "ビルド4の開始を確認しました。"),
            ("配置の候補", "検証台本の構文確認を保存しました。"),
            ("引き継ぎ", "続いて Vitest 全体を実行しています。"),
            ("問題数設定", "今の状態をまとめます。")
        ]
        var tabs: [[String: Any]] = [], lines: [String: Any] = [:]
        for (i, item) in items.enumerated() {
            let id = "sample\(i)"
            let state = i < 5 ? "working" : i < 7 ? "waiting" : "done"
            let model = i == 5 ? "claude-haiku-5-5" : "claude-opus-5-5"
            let effort = i < 7 ? "medium" : i == 7 ? "xhigh" : "max"
            var tab: [String: Any] = ["tabId": id, "claudeSessionId": id, "displayName": item.0,
                "agentKind": "claude", "uiState": state, "role": i == 4 ? "work" : "talk",
                "sessionStatus": ["model": model, "effort": effort]]
            if i == 4 { tab["parentTabId"] = "sample3" }
            tabs.append(tab)
            lines[id] = ["text": item.1, "turnEndedAt": now - Double(i) * 60_000]
        }
        let events: [[String: Any]] = [
            ["id": "report", "at": now, "kind": "report", "tabIds": ["sample7"], "text": items[7].1],
            ["id": "limit", "at": now - 1, "kind": "limit", "tabIds": ["sample3", "sample4"],
             "rootTabId": "sample3", "text": ""]
        ]
        let overview: [String: Any] = ["workspaces": [["id": "sample", "panes": [["tabs": tabs]]]]]
        let samples: [String: Any] = ["overview": overview, "lines": ["lines": lines],
                                      "activity": ["events": events, "hasMore": false]]
        return samples.compactMapValues { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }
    #endif
    static let bodies: [String: Data] = {
        #if DEBUG
        if density { return densityBodies() }
        #endif
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return Dictionary(uniqueKeysWithValues: ["overview", "lines", "activity"].compactMap { name in
            guard let value = object[name], let body = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
            return (name, body)
        })
    }()
    static let talkBodies: [String: Data] = {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let talks = object["talks"] as? [String: Any] else { return [:] }
        return talks.compactMapValues { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }()
    static let now: Double = {
        struct Clock: Decodable { let now: Double }
        return (try? JSONDecoder().decode(Clock.self, from: data))?.now ?? Date().timeIntervalSince1970 * 1000
    }()
    static var cacheDirectory: URL? {
        #if DEBUG
        if density { return SituationCache.defaultDirectory?.appendingPathComponent("activity-density", isDirectory: true) }
        #endif
        let suffix = TalkLaunch.argument("-PocketStubActivityNoCache") == "YES"
            ? "activity-empty-\(ProcessInfo.processInfo.processIdentifier)" : "activity-fixture"
        return SituationCache.defaultDirectory?.appendingPathComponent(suffix, isDirectory: true)
    }
    static func prepareCache(base: String, directory: URL?) {
        guard PocketStub.activityActive, TalkLaunch.argument("-PocketStubActivitySeed") == "YES",
              TalkLaunch.argument("-PocketStubActivityNoCache") != "YES" else { return }
        let cache = SituationCache(base: base, directory: directory)
        if let overview = bodies["overview"] { cache.save(overview: overview) }
        if let lines = bodies["lines"] { cache.save(lines: lines) }
        if let page = page(limit: 20, before: nil) { cache.save(activity: page) }
    }
    static func seedTalks() {
        guard PocketStub.activityActive, TalkLaunch.argument("-PocketStubNoSeed") != "YES" else { return }
        for (id, body) in talkBodies {
            if let value = try? JSONDecoder().decode(TalkResponse.self, from: body) {
                TalkCache(base: PocketStub.base, sessionID: id).save(value.events)
            }
        }
    }
    static func page(limit: Int, before: Double?) -> Data? {
        guard let body = bodies["activity"], let all = try? JSONDecoder().decode(ActivityPage.self, from: body) else { return nil }
        let events = all.events.filter { before == nil || $0.at < before! }
        let selected = Array(events.prefix(max(1, min(100, limit))))
        let eventData = try? JSONEncoder().encode(selected)
        guard let eventData, let rawEvents = try? JSONSerialization.jsonObject(with: eventData) else { return nil }
        return try? JSONSerialization.data(withJSONObject: [
            "events": rawEvents, "hasMore": events.count > selected.count,
            "generatedAt": Date(timeIntervalSince1970: now / 1000).ISO8601Format()
        ], options: [.sortedKeys])
    }
    static let roles = OSAllocatedUnfairLock(initialState: [String: String]())
    static func answer(_ request: URLRequest) -> (Int, String, Double)? {
        guard PocketStub.activityActive, let url = request.url else { return nil }
        let path = url.path, method = request.httpMethod ?? "GET"
        func reply(_ data: Data?, _ delay: Double = PocketStub.getDelay) -> (Int, String, Double) {
            guard let data else { return (500, #"{"error":"fixtureMissing"}"#, 0) }
            return (200, String(decoding: data, as: UTF8.self), delay)
        }
        if path.hasSuffix("/api/launch") && method == "POST" {
            // Return an existing fixture tab so automatic list navigation can be verified.
            return (200, #"{"tabId":"a6804a90-c07e-4296-bbec-88376ec53414","sessionId":"fixture-launch","target":"claude-opus","placement":"behind","activated":false}"#, PocketStub.postDelay)
        }
        if path.hasSuffix("/api/seat/role") && method == "POST" {
            if TalkLaunch.argument("-PocketStubRoleFailure") == "YES" { return (500, #"{"error":"stubRoleFailure"}"#, PocketStub.postDelay) }
            if let body = request.httpBody,
               let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = object["tabId"] as? String, let role = object["role"] as? String {
                roles.withLock { $0[id] = role == "background" ? "work" : role }
            }
            return (200, #"{"ok":true}"#, PocketStub.postDelay)
        }
        guard method == "GET" else { return nil }
        if path.hasSuffix("/api/launch/agents") {
            return (200, #"{"agents":[{"target":"claude-opus","label":"Claude","models":[],"efforts":[],"acceptsSpec":false,"tracksSession":false}],"placements":["front","behind"],"defaultPlacement":"behind"}"#, PocketStub.getDelay)
        }
        if path.hasSuffix("/api/launch/presets") {
            return (200, #"{"presets":["C:/Users/example"]}"#, PocketStub.getDelay)
        }
        if path.hasSuffix("/api/overview") {
            guard let body = bodies["overview"],
                  var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  var workspaces = object["workspaces"] as? [[String: Any]] else { return reply(nil) }
            let changed = roles.withLock { $0 }
            for w in workspaces.indices {
                guard var panes = workspaces[w]["panes"] as? [[String: Any]] else { continue }
                for p in panes.indices {
                    guard var tabs = panes[p]["tabs"] as? [[String: Any]] else { continue }
                    for t in tabs.indices {
                        if let id = tabs[t]["tabId"] as? String, let role = changed[id] { tabs[t]["role"] = role }
                        if TalkLaunch.argument("-PocketStubActivityLegacy") == "YES" {
                            for key in ["displayName", "nameSource", "role", "parentTabId", "rootTabId"] { tabs[t][key] = nil }
                        }
                    }
                    panes[p]["tabs"] = tabs
                }
                workspaces[w]["panes"] = panes
            }
            object["workspaces"] = workspaces
            return reply(try? JSONSerialization.data(withJSONObject: object))
        }
        if path.hasSuffix("/api/lines") { return reply(bodies["lines"]) }
        if path.hasSuffix("/api/activity") {
            if TalkLaunch.argument("-PocketStubActivityLegacy") == "YES" { return (404, #"{"error":"notFound"}"#, 0) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let limit = query.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 20
            let before = query.first { $0.name == "before" }?.value.flatMap(Double.init)
            return reply(page(limit: limit, before: before))
        }
        let parts = path.split(separator: "/").map(String.init)
        if let index = parts.firstIndex(of: "talk"), parts.indices.contains(index + 1) {
            let id = parts[index + 1]
            guard talkBodies[id] != nil else { return nil }
            if parts.last == "wait" { return (200, #"{"events":[],"changed":false}"#, max(5, PocketStub.getDelay)) }
            if parts.last == "ask" { return (200, #"{"available":true,"ask":null,"fingerprint":null}"#, PocketStub.getDelay) }
            return reply(talkBodies[id])
        }
        return nil
    }
}
