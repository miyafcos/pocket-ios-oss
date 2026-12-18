import Foundation
import os

/// Synthetic seats and close receipts, enabled only inside the in-process stub.
enum SeatCloseStubFixture {
    static var active: Bool { PocketStub.active && TalkLaunch.argument("-PocketStubSeatClose") == "YES" }
    struct State {
        var closed = Set<String>()
        var confirmations: [Bool] = []
        /// Names the stub's PC has been given, by tab id, and every label it was asked for.
        var renamed: [String: String] = [:]
        var renameLabels: [String] = []
        /// List reads served after the first rename request: proof the phone looked again.
        var overviewsAfterRename = 0
    }
    static let state = OSAllocatedUnfairLock(initialState: State())

    /// What the stub's list rows and talk title say after a rename. `follows` is the server's contract
    /// (the name the PC shows). `stale` keeps mycmux's automatic name in the rows, as a server that has
    /// not yet picked up the label would: the phone shows its own name while the request is open, then the list's name.
    static var listFollowsRename: Bool { TalkLaunch.argument("-PocketStubSeatRenameList") != "stale" }

    static func prepare() {
        guard active else { return }
        state.withLock { $0 = State() }
    }

    static var receipts: String {
        state.withLock {
            "requests=\($0.confirmations.count) confirmBusy=" + $0.confirmations.map { $0 ? "true" : "false" }.joined(separator: ",")
                + ($0.renameLabels.isEmpty ? "" : " renames=" + $0.renameLabels.joined(separator: ",")
                    + " overviewsAfterRename=\($0.overviewsAfterRename)")
        }
    }

    static func answer(_ request: URLRequest) -> (Int, String, Double)? {
        guard active, let url = request.url else { return nil }
        let path = url.path, method = request.httpMethod ?? "GET"
        func json(_ object: [String: Any], status: Int = 200, delay: Double = PocketStub.getDelay) -> (Int, String, Double) {
            (status, String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self), delay)
        }
        if method == "POST", path.hasSuffix("/rename"), path.contains("/api/talk/") {
            let parts = path.split(separator: "/").map(String.init)
            let session = parts.dropLast().last ?? ""
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let label = body["label"] as? String ?? ""
            state.withLock { $0.renameLabels.append(label) }
            switch TalkLaunch.argument("-PocketStubSeatRenameResult") ?? "ok" {
            case "renameFailed": return json(["error": "renameFailed"], status: 502, delay: PocketStub.postDelay)
            case "sessionNotAllowed": return json(["error": "sessionNotAllowed"], status: 404, delay: PocketStub.postDelay)
            case "labelInvalid": return json(["error": "labelInvalid"], status: 400, delay: PocketStub.postDelay)
            case "unavailable": return json(["error": "bridgeUnavailable"], status: 503, delay: PocketStub.postDelay)
            default: break
            }
            let tabID = session.hasPrefix("talk-") ? String(session.dropFirst(5)) : session.hasPrefix("pty-") ? String(session.dropFirst(4)) : session
            state.withLock { $0.renamed[tabID] = label }
            return json(["sessionId": session, "label": label], delay: PocketStub.postDelay)
        }
        if method == "POST", path.hasSuffix("/api/tab/close") {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let id = body["tabId"] as? String ?? "", confirmed = body["confirmBusy"] as? Bool ?? false
            state.withLock { $0.confirmations.append(confirmed) }
            let result = TalkLaunch.argument("-PocketStubSeatCloseResult") ?? "closed"
            if result == "busy", !confirmed {
                return json(["error": "tabBusy", "state": "working"], status: 409, delay: PocketStub.postDelay)
            }
            if result == "lastTabRefused" {
                return json(["error": result], status: 409, delay: PocketStub.postDelay)
            }
            if result == "unavailable" {
                return json(["error": "bridgeUnavailable"], status: 503, delay: PocketStub.postDelay)
            }
            state.withLock { $0.closed.insert(id) }
            if result == "alreadyClosed" { return json(["error": "tabNotFound"], status: 404, delay: PocketStub.postDelay) }
            if result == "closing" { return json(["error": "tabClosing"], status: 409, delay: PocketStub.postDelay) }
            return json(["closed": true, "tabId": id, "terminalSessionId": body["terminalSessionId"] ?? "",
                         "paneId": "close-pane", "workspaceId": "close-workspace", "paneRemoved": false, "state": "idle"],
                        delay: PocketStub.postDelay)
        }
        guard method == "GET" else { return nil }
        if path.hasSuffix("/api/overview") {
            let now = Date().timeIntervalSince1970 * 1000
            let renamed = state.withLock { value -> [String: String] in
                if !value.renameLabels.isEmpty { value.overviewsAfterRename += 1 }
                return value.renamed
            }
            func tab(_ id: String, _ original: String, _ uiState: String, role: String = "talk", agent: String = "claude") -> [String: Any] {
                let name = listFollowsRename ? renamed[id] ?? original : original
                var value: [String: Any] = ["tabId": id, "terminalSessionId": "pty-" + id, "displayName": name,
                    "title": name, "kind": "terminal", "type": "terminal", "agent": agent, "role": role,
                    "uiState": uiState, "status": uiState == "waiting" ? "attention" : uiState,
                    "screenObserved": true, "linkable": true, "lastOutputAt": now - 60_000]
                if agent == "claude" { value["claudeSessionId"] = "talk-" + id }
                return value
            }
            var child = tab("child", "サンプル企画 子席", "working", role: "background")
            let parent = TalkLaunch.argument("-PocketStubSeatCloseWorkingParent") == "YES" ? "working" : "idle"
            child["parentTabId"] = parent; child["rootTabId"] = parent
            var file = tab("file", "サンプル資料", "idle", role: "file")
            file["kind"] = "web"; file["type"] = "browser"
            let all = [tab("idle", "サンプル企画", "idle"), tab("working", "サンプル学院 作業", "working"),
                       tab("waiting", "サンプル学院 返事", "waiting"), tab("unknown", "サンプル企画 未観測", "unknown"),
                       tab("codex", "サンプル企画 Codex", "idle", agent: "codex"), child, file]
            let closed = state.withLock { $0.closed }
            let tabs = all.filter { !closed.contains($0["tabId"] as? String ?? "") }
            return json(["workspaces": [["id": "close-workspace", "name": "サンプル企画", "panes": [["paneId": "close-pane", "tabs": tabs]]]]])
        }
        if path.hasSuffix("/api/lines") { return json(["lines": [:]]) }
        if path.hasSuffix("/api/activity") { return json(["events": [], "hasMore": false]) }
        let parts = path.split(separator: "/").map(String.init)
        if let index = parts.firstIndex(of: "talk"), parts.indices.contains(index + 1) {
            let id = parts[index + 1]
            guard id.hasPrefix("talk-") || id.hasPrefix("pty-") else { return nil }
            if parts.last == "wait" { return (200, #"{"events":[],"changed":false}"#, 5) }
            if parts.last == "ask" { return (200, #"{"available":true,"ask":null}"#, PocketStub.getDelay) }
            let tabID = id.hasPrefix("talk-") ? String(id.dropFirst(5)) : String(id.dropFirst(4))
            let title = listFollowsRename ? state.withLock { $0.renamed[tabID] } ?? "サンプル企画" : "サンプル企画"
            return json(["title": title, "agent": id == "pty-codex" ? "codex" : "claude", "status": "idle",
                         "canSend": true, "screenObserved": true, "source": "transcript", "atStart": true,
                         "events": [["role": "assistant", "ts": Date().ISO8601Format(), "text": "サンプルの会話です。", "cursor": 1]]])
        }
        return nil
    }
}
