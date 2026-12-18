import Foundation
import os

/// In-process server for the Antigravity UI flow and screenshots.
enum AntigravityStubFixture {
    private static let terminalPrefix = "pty-11111111-1111-4111-8111-111111111111-22222222-2222-4222-8222-222222222222-"
    static let terminalID = terminalPrefix + "33333333-3333-4333-8333-333333333333"
    static let launchedID = terminalPrefix + "44444444-4444-4444-8444-444444444444"
    private static let conversation = "55555555-5555-4555-8555-555555555555"
    private static let nextConversation = "66666666-6666-4666-8666-666666666666"
    private static let launchedConversation = "77777777-7777-4777-8777-777777777777"
    private static let firstCursor = 4_622_279_237_436_672
    private static let cursorBlock = 1 << 30
    private static let cursorStep = 256
    static let model = "Gemini 3.8 Flash (Low)"
    static let replyText = "Sample Antigravity reply"
    static let question = "Run this command?\ncmd /d /c echo SAMPLE_APPROVAL"
    static let colorQuestion = "Which color do you prefer?"
    static let fingerprint = String(repeating: "a", count: 64)

    private struct State {
        var sent: String?
        var choice: Int?
        var launched = false
        var interrupted = false
        var switched = false
        var sendAttempts = 0
        var unconfirmedAnswers = 0
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func answer(_ request: URLRequest, arguments: [String] = ProcessInfo.processInfo.arguments)
        -> (Int, String, Double)? {
        func enabled(_ flag: String) -> Bool {
            guard let i = arguments.firstIndex(of: flag), arguments.indices.contains(i + 1) else { return false }
            return arguments[i + 1] == "YES"
        }
        guard enabled("-PocketStub"), enabled("-PocketStubAgy"), let url = request.url else { return nil }
        let path = url.path
        let method = request.httpMethod ?? "GET"
        func reply(_ object: [String: Any], status: Int = 200, delay: Double = 0.05) -> (Int, String, Double) {
            let data = try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
            return (status, String(decoding: data, as: UTF8.self), delay)
        }

        let status: [String: Any] = ["model": model, "effort": "low", "at": "2026-11-20T00:00:00Z", "contextTokens": NSNull()]
        let workspace = "agy-sample-workspace", paneID = "agy-sample-pane"
        let room = "/api/talk/" + terminalID
        let launchedRoom = "/api/talk/" + launchedID
        let blocked = enabled("-PocketStubAgyReadOnly")
        let asksQuestion = enabled("-PocketStubAgyQuestion")
        let asksApproval = enabled("-PocketStubAgyApproval")
        let rejectsOperation = enabled("-PocketStubAgyOperationChanged")
        let answerNotConfirmed = enabled("-PocketStubAgyKeyNotConfirmed")
        let switchesAgent = enabled("-PocketStubAgyAgentChanged")
        let replacement = arguments.firstIndex(of: "-PocketStubAgyReplacement")
            .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        let replacementClaudeID = "88888888-8888-4888-8888-888888888888"
        let terminalFallback = enabled("-PocketStubAgyTerminalFallback")
        let prompt = asksQuestion ? colorQuestion : question
        let answerLabel = asksQuestion ? "Sample answer received" : "Sample approval received"
        let current = state.withLock { $0 }
        let running = enabled("-PocketStubAgyWorking") && !current.interrupted
        let waiting = (current.sent != nil || asksQuestion || asksApproval) && current.choice == nil
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let agentSessionID = current.switched ? nextConversation : conversation
        let process = current.switched ? "fixture-process-2" : "fixture-process-1"
        func pane(launched: Bool) -> [String: Any] {
            let state = launched ? "idle" : waiting ? "attention" : blocked ? "unobserved" : running ? "working" : "idle"
            let observed = state != "unobserved"
            let uiState: Any = observed ? (state == "attention" ? "waiting" : state) as Any : NSNull()
            return ["status": state, "uiState": uiState, "canSend": state == "idle",
                    "canUpload": false, "canInterrupt": state == "working",
                    "screenObserved": observed, "agentStatusStale": !observed]
        }
        func cursor(launched: Bool) -> Int {
            firstCursor + (launched ? 2 : current.switched ? 1 : 0) * cursorBlock
        }
        func isOldCursor(_ value: Int?, launched: Bool) -> Bool {
            guard let value else { return false }
            return value < 0 || value / cursorBlock != cursor(launched: launched) / cursorBlock
        }
        func conversationChanged(session: String, process: String) -> (Int, String, Double) {
            reply(["error": "agyConversationChanged", "agentSessionId": session, "agentProcess": process], status: 409)
        }
        func events(after: Int? = nil, before: Int? = nil, launched: Bool) -> [[String: Any]] {
            let first = cursor(launched: launched)
            let text = launched ? "Sample launch is ready" : current.switched ? "Second Antigravity conversation" : replyText
            var rows = [(role: "assistant", text: text, cursor: first)]
            if !launched, let sent = current.sent { rows.append(("user", sent, first + cursorStep)) }
            if !launched, let choice = current.choice { rows.append(("assistant", "\(answerLabel): \(choice)", first + 2 * cursorStep)) }
            if !launched, ((current.switched || rejectsOperation) && current.sendAttempts > 1) || current.unconfirmedAnswers > 1 {
                rows.append(("assistant", "Unexpected automatic retry", first + 3 * cursorStep))
            }
            return rows.filter { $0.cursor > (after ?? -1) && $0.cursor < (before ?? Int.max) }.map {
                ["role": $0.role, "text": $0.text, "cursor": String($0.cursor), "toolCount": 0]
            }
        }

        if method == "GET" {
            switch path {
            case "/pocket/api/overview":
                let now = Date().timeIntervalSince1970 * 1000
                var rows: [[String: Any]] = [
                    ["tabId": "agy-sample-tab", "terminalSessionId": terminalID, "title": "調査のサンプル",
                     "agent": "agy", "appKind": "antigravity", "agentSessionId": agentSessionID, "sessionStatus": status,
                     "kind": "terminal", "role": "talk", "linkable": true, "lastOutputAt": now]
                        .merging(pane(launched: false)) { _, incoming in incoming },
                    ["tabId": "agy-codex-tab", "terminalSessionId": "agy-codex-pty", "title": "実装のサンプル",
                     "agent": "codex", "appKind": "codex", "sessionStatus": ["model": "gpt-6.1-sol", "effort": "high"],
                     "kind": "terminal", "role": "talk", "linkable": true, "status": "idle", "lastOutputAt": now - 1000]
                ]
                if current.switched {
                    if replacement == "closed" { rows.removeFirst() }
                    if replacement == "none" || replacement == "claude" {
                        rows[0]["agent"] = replacement
                        rows[0]["appKind"] = nil
                        rows[0]["sessionStatus"] = nil
                        rows[0]["agentSessionId"] = nil
                        if replacement == "claude" { rows[0]["claudeSessionId"] = replacementClaudeID }
                    }
                }
                return reply(["activeWorkspaceId": workspace, "workspaces": [
                    ["id": workspace, "name": "サンプル", "panes": [["paneId": paneID, "tabs": rows]]]
                ]])
            case "/pocket/api/lines":
                return reply(["lines": ["term:" + terminalID: ["text": replyText],
                                        "term:agy-codex-pty": ["text": "Sample Codex reply"]]])
            case "/pocket/api/launch/agents":
                return reply(["agents": [
                    ["target": "shell", "label": "Shell", "models": [], "efforts": [],
                     "acceptsSpec": false, "tracksSession": false],
                    ["target": "claude", "label": "Claude Code", "models": [], "efforts": [],
                     "acceptsSpec": true, "tracksSession": true],
                    ["target": "codex", "label": "Codex", "models": [], "efforts": [],
                     "acceptsSpec": true, "tracksSession": false],
                    ["target": "claude-codex", "label": "claude-codex", "models": [], "efforts": [],
                     "acceptsSpec": true, "tracksSession": true],
                    ["target": "grok", "label": "Grok Build", "models": [], "efforts": [],
                     "acceptsSpec": true, "tracksSession": false],
                    ["target": "agy", "label": "Antigravity (agy)",
                     "models": [["value": "gemini-3.8-flash-low", "label": model]],
                     "efforts": ["low", "medium", "high", "xhigh", "max"],
                     "acceptsSpec": true, "tracksSession": false],
                    ["target": "hermes", "label": "Hermes", "models": [], "efforts": [],
                     "acceptsSpec": false, "tracksSession": false],
                    ["target": "omp", "label": "Oh My Pi", "models": [], "efforts": [],
                     "acceptsSpec": false, "tracksSession": false]
                ], "placements": ["front", "behind"], "defaultPlacement": "front"])
            case "/pocket/api/launch/presets":
                return reply(["presets": ["C:/Sample"]])
            case "/pocket/api/launch/status":
                return reply(["exists": current.launched, "status": "idle"])
            case "/pocket/api/reservations":
                guard let id = query.first(where: { $0.name == "session" })?.value,
                      id == terminalID || id == launchedID else { return nil }
                if enabled("-PocketStubAgyReservation404") {
                    return reply(["error": "sessionNotAllowed"], status: 404)
                }
                return reply(["reservations": []])
            case "/pocket" + room, "/pocket" + launchedRoom:
                let launched = path.hasSuffix(launchedID)
                guard !launched || current.launched else { return nil }
                let after = query.first(where: { $0.name == "after" })?.value.flatMap(Int.init)
                let before = after == nil ? query.first(where: { $0.name == "before" })?.value.flatMap(Int.init) : nil
                if !launched && current.switched && replacement != nil {
                    return reply(["error": "sessionNotAllowed"], status: 404)
                }
                if !launched && current.switched && switchesAgent {
                    return reply([
                        "title": "調査のサンプル", "agent": "codex", "appKind": "codex",
                        "terminalSessionId": terminalID, "agentSessionId": nextConversation,
                        "sessionStatus": ["model": "gpt-6.1-sol", "effort": "high"],
                        "source": "transcript", "atStart": true, "nextBefore": NSNull(), "status": "idle", "canSend": true,
                        "events": [["role": "assistant", "text": "Sample Codex replacement history", "cursor": 1]],
                    ])
                }
                let stale = isOldCursor(after ?? before, launched: launched)
                let fallback = terminalFallback && !launched
                var fields: [String: Any] = [
                    "title": launched ? "起動のサンプル" : "調査のサンプル",
                    "agent": "agy", "appKind": "antigravity", "sessionStatus": status,
                    "terminalSessionId": launched ? launchedID : terminalID,
                    "agentSessionId": launched ? launchedConversation : agentSessionID,
                    "agentProcess": launched ? "fixture-launched-process" : process,
                    "source": fallback ? "terminal" : "transcript", "nextBefore": NSNull(),
                    "atStart": fallback || stale || after == nil,
                    "events": fallback ? [] : events(after: stale ? nil : after, before: stale ? nil : before, launched: launched),
                ]
                if fallback {
                    fields["reason"] = "agyRecordMissing"
                    fields["lines"] = ["Sample Antigravity terminal screen"]
                } else {
                    fields["unknownStepTypes"] = [String: Int]()
                    if stale { fields["reason"] = "agyConversationChanged" }
                    if after != nil { fields["hasMore"] = false }
                }
                return reply(fields.merging(pane(launched: launched)) { _, incoming in incoming })
            case "/pocket/api/talk/" + replacementClaudeID where current.switched && replacement == "claude":
                return reply([
                    "title": "調査のサンプル", "agent": "claude", "claudeSessionId": replacementClaudeID,
                    "terminalSessionId": terminalID, "agentSessionId": replacementClaudeID,
                    "source": "transcript", "atStart": true, "status": "idle",
                    "events": [["role": "assistant", "text": "Sample Claude replacement history", "cursor": "1"]],
                ])
            case "/pocket/api/talk/" + replacementClaudeID + "/wait" where current.switched && replacement == "claude":
                return reply(["events": [], "changed": false, "agentSessionId": replacementClaudeID], delay: 3)
            case "/pocket" + room + "/wait", "/pocket" + launchedRoom + "/wait":
                let launched = path.hasSuffix(launchedID + "/wait")
                let after = query.first(where: { $0.name == "cursor" })?.value.flatMap(Int.init)
                if !launched && current.switched && switchesAgent {
                    return reply(["events": [], "changed": false, "agentSessionId": nextConversation,
                                  "pane": ["status": "idle", "uiState": "idle", "canSend": true]], delay: 3)
                }
                let reason = terminalFallback && !launched ? "agyRecordMissing"
                    : isOldCursor(after, launched: launched) ? "agyConversationChanged" : nil
                let diff = reason == nil ? events(after: after, launched: launched) : []
                var fields: [String: Any] = [
                    "events": diff, "changed": !diff.isEmpty, "agent": "agy",
                    "agentSessionId": launched ? launchedConversation : agentSessionID,
                    "agentProcess": launched ? "fixture-launched-process" : process,
                    "source": reason == nil ? "transcript" : "terminal", "pane": pane(launched: launched),
                    "sessionStatus": status, "nextBefore": NSNull(), "atStart": after == nil || reason != nil,
                ]
                if let reason { fields["reason"] = reason }
                else {
                    fields["hasMore"] = false
                    fields["unknownStepTypes"] = [String: Int]()
                }
                return reply(fields, delay: diff.isEmpty && reason == nil ? 3 : 0.05)
            case "/pocket" + room + "/ask":
                if waiting {
                    let options: [[String: Any]] = asksQuestion ? [
                        ["index": 1, "label": "(Recommended) Red", "role": "option"],
                        ["index": 2, "label": "Blue", "role": "option"],
                        ["index": 3, "label": "Write-in...", "role": "unsupported"]
                    ] : [
                            ["index": 1, "label": "Yes, run command", "role": "option"],
                            ["index": 2, "label": "Yes, and always allow in this conversation", "role": "unsupported"],
                            ["index": 3, "label": "Yes, and always allow (Persist to settings.json)", "role": "unsupported"],
                            ["index": 4, "label": "No, cancel", "role": "option"]
                    ]
                    return reply(["available": true, "fingerprint": fingerprint, "freeTextAllowed": false, "pending": NSNull(), "ask": [
                        "kind": "single", "question": prompt, "multi_select": false, "options": options
                    ]])
                }
                return reply(["available": true, "ask": NSNull(), "pending": NSNull(), "freeTextAllowed": false])
            default: return nil
            }
        }
        guard method == "POST" else { return nil }
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let sendPath = "/pocket/api/term/" + terminalID + "/send"
        if path == sendPath { state.withLock { $0.sendAttempts += 1 } }
        if [sendPath, "/pocket" + room + "/ask", "/pocket" + room + "/key"].contains(path) {
            let fromNotification = path != sendPath && enabled("-PocketStubAgyNotificationAnswer")
                && body?["expectedAgentSessionId"] == nil && body?["expectedAgentProcess"] == nil
                && body?["fingerprint"] as? String == fingerprint
            if !fromNotification {
                guard body?["expectedAgentSessionId"] as? String == agentSessionID,
                      body?["expectedAgentProcess"] as? String == process else {
                    return conversationChanged(session: agentSessionID, process: process)
                }
            }
        }
        switch path {
        case sendPath:
            if let replacement {
                state.withLock { $0.switched = true }
                return reply(["error": "agyConversationChanged", "agentSessionId": NSNull(),
                              "agentProcess": NSNull(), "agent": replacement == "closed" ? NSNull() : replacement as Any],
                             status: 409)
            }
            if switchesAgent {
                state.withLock { $0.switched = true }
                return reply(["error": "agyConversationChanged", "agentSessionId": NSNull(),
                              "agentProcess": NSNull(), "agent": "codex"], status: 409)
            }
            if enabled("-PocketStubAgyConversationChanged"), !current.switched {
                state.withLock { $0.switched = true }
                return conversationChanged(session: nextConversation, process: "fixture-process-2")
            }
            if rejectsOperation {
                return reply(["error": "agyOperationChanged"], status: 409)
            }
            guard !blocked, !running, !waiting, let text = body?["text"] as? String, !text.isEmpty else {
                return reply(["error": "termNotReady"], status: 409)
            }
            state.withLock { $0.sent = text }
            return reply(["result": "delivered"])
        case "/pocket" + room + "/ask":
            let option = (body?["answers"] as? [String: Int])?[prompt]
            guard body?["fingerprint"] as? String == fingerprint, let option,
                  option == 1 || option == (asksQuestion ? 2 : 4) else { return reply(["error": "askChanged"], status: 409) }
            if answerNotConfirmed {
                state.withLock { $0.unconfirmedAnswers += 1 }
                return reply(["error": "keyNotConfirmed"], status: 409)
            }
            let accepted = state.withLock { value -> Bool in
                guard value.choice == nil else { return false }
                value.choice = option
                return true
            }
            guard accepted else { return reply(["error": "askChanged"], status: 409) }
            return reply(["result": "delivered"])
        case "/pocket" + room + "/key":
            if running, body?["key"] as? String == "esc", body?["fingerprint"] == nil {
                state.withLock { $0.interrupted = true }
                return reply(["sent": true, "key": "esc", "picker": NSNull(), "dialog": NSNull()])
            }
            guard asksApproval, current.choice == nil,
                  body?["fingerprint"] as? String == fingerprint,
                  let key = body?["key"] as? String, key == "enter" || key == "esc" else {
                return reply(["error": "dialogChanged"], status: 409)
            }
            if answerNotConfirmed {
                state.withLock { $0.unconfirmedAnswers += 1 }
                return reply(["error": "keyNotConfirmed"], status: 409)
            }
            state.withLock { $0.choice = key == "enter" ? 1 : 4 }
            return reply(["sent": true, "key": key, "picker": NSNull(), "dialog": NSNull()])
        case "/pocket/api/launch":
            guard body?["target"] as? String == "agy", body?["model"] as? String == "gemini-3.8-flash-low",
                  body?["effort"] as? String == "xhigh" else {
                return reply(["error": "launchModelInvalid"], status: 400)
            }
            state.withLock { $0.launched = true }
            return reply(["tabId": "agy-launched-tab", "sessionId": launchedID,
                          "workspaceId": workspace, "target": "agy"])
        default: return nil
        }
    }
}
