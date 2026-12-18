import Foundation
import Observation
import os
import CryptoKit

/// Synthetic responses are opt-in and never reach a PC.
enum TalkSelectStubFixture {
    static var active: Bool { PocketStub.active && TalkLaunch.argument("-PocketStubSelect") == "YES" }
    #if DEBUG
    static func interruptedAnswer(_ session: String) -> TalkAnswerAttempt? {
        guard active, session == PocketStub.room, TalkLaunch.argument("-PocketStubAskFree") == "interrupted" else { return nil }
        let ask = TalkAsk(kind: "question", question: "色を選んでください", multi_select: false,
                          options: [.init(index: 1, label: "青", role: "option"), .init(index: 2, label: "赤", role: "option")])
        return TalkAnswerAttempt(questionKey: TalkAnswerCopy.questionKey(ask), requestID: "request-a",
            step: TalkAnswerAttempt.step(of: ask), checksReceipt: true, originalFingerprint: "original")
    }
    #endif

    // Only the opted-in dry UI fixture uses this clock. Keep each state
    // observable until XCTest releases it, including the pending POST.
    @MainActor @Observable final class AnswerSteps {
        private(set) var action: String?
        private var tick = 0
        private var now = ContinuousClock.now
        @ObservationIgnored private var next: AsyncStream<Void>.Continuation?

        func pause(_ name: String) async {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            action = name
            next = continuation
            for await _ in stream { break }
            if action == name { action = nil; next = nil }
        }

        func advance() {
            next?.finish()
            next = nil
            action = nil
        }

        var clock: TalkStore.ReceiptClock {
            .init(now: { self.now }, sleep: { deadline in
                self.tick += 1
                await self.pause(self.tick == 1 ? "checkReceipt" : "checkReceipt\(self.tick)")
                try Task.checkCancellation()
                self.now = deadline
            })
        }
    }

    struct Record: Codable, Sendable { var route: String; var body: String }
    private struct State: Sendable {
        var kind = TalkLaunch.argument("-PocketStubPicker") ?? ""
        var working = TalkLaunch.argument("-PocketStubSelectWorking") == "YES"
        var question = TalkLaunch.argument("-PocketStubSelectAsk") == "YES"
        var questionStep = 0
        var cursor = TalkLaunch.argument("-PocketStubPicker") == "approval" ? 1 : 2
        var version = 0
        var records: [Record] = []
        var changed = false
        var resultAt: Double?
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let modelJSON = #"{"available":true,"ask":null,"fingerprint":null,"picker":{"kind":"picker","agent":"claude","title":"Select model","notes":["Switch between Claude models. Your pick becomes the default for new","sessions. For other/previous model names, specify with --model."],"rows":[{"number":1,"text":"Default (recommended)  Opus 5.5 · Best for everyday, complex tasks","cursor":false,"checked":false},{"number":2,"text":"Opus 5.5             For complex work and everyday tasks","cursor":true,"checked":true},{"number":3,"text":"Fable 5.1              For your toughest challenges","cursor":false,"checked":false}],"more":{"above":false,"below":true,"text":"… +9 models"},"adjust":{"text":"High effort","keys":["left","right"]},"body":[],"actions":[{"key":"enter","text":"Enter to set as default","label":"既定にする","persists":true},{"key":"s","text":"s to use this session only","label":"この席だけ","persists":false},{"key":"esc","text":"Esc to cancel","label":"閉じる","persists":false}],"keys":["up","down","left","right","enter","s","esc"],"fingerprint":"<ピッカーの範囲 (▔ の行から足元の行まで) の行を改行でつないだ文字列の sha256 の 16 進 64 字>"}}"#
    private static let effortJSON = #"{"available":true,"ask":null,"fingerprint":null,"picker":{"kind":"picker","agent":"claude","title":"Effort","notes":[],"rows":[],"more":null,"adjust":{"text":"","keys":["left","right"]},"body":["Faster                             Smarter","────────────────────▲─────────────────────      Ultracode  off","low     medium     high     xhigh      max      Tab to toggle"],"actions":[{"key":"enter","text":"Enter to confirm","label":"決定","persists":true},{"key":"s","text":"s for this session only","label":"この席だけ","persists":false},{"key":"esc","text":"Esc to cancel","label":"閉じる","persists":false},{"key":"tab","text":"Tab to toggle","label":"切り替え","persists":null}],"keys":["left","right","enter","s","esc","tab"],"fingerprint":"<同上>"}}"#
    private static let skillsJSON = #"{"skills":[{"id":"minutes-summary","label":"議事録を要約","category":"office","glyph":"要","line":"会議の記録を、決まったことと次の行動に分けて要約する","description":"会議の議事録や文字起こしを読み、決まったこと・宿題・次の行動に分けて短くまとめる。担当と期日が書かれていれば表にし、決まっていない点は最後に並べる。","kind":"own","agents":["claude","codex"],"calls":{"claude":"/minutes-summary","codex":"$minutes-summary"},"aliases":[],"usageCount":2,"lastUsedAt":1785717924964,"plugin":null,"docPath":"C:\\Users\\example\\.claude\\skills\\minutes-summary\\SKILL.md","isNew":false},{"id":"table-tidy","label":"表を整形","category":"office","glyph":"表","line":"貼り付けた表の列と書式をそろえる","description":"貼り付けた表や CSV の列名・日付・数値の書式をそろえる。空欄と重複を先に一覧にしてから、整えた表を返す。","kind":"own","agents":["claude","codex"],"calls":{"claude":"/table-tidy","codex":"$table-tidy"},"aliases":[],"usageCount":0,"lastUsedAt":null,"plugin":null,"docPath":"C:\\Users\\example\\.claude\\skills\\table-tidy\\SKILL.md","isNew":false},{"id":"reply-draft","label":"返信を下書き","category":"office","glyph":"返","line":"届いたメールへの返信を下書きする","description":"届いたメールを読み、聞かれていることへの答えと、こちらから確かめたいことを分けて返信の下書きを作る。送信はせず、下書きのまま返す。","kind":"own","agents":["claude","codex"],"calls":{"claude":"/reply-draft","codex":"$reply-draft"},"aliases":[],"usageCount":2,"lastUsedAt":1787668624145,"plugin":null,"docPath":"C:\\Users\\example\\.claude\\skills\\reply-draft\\SKILL.md","isNew":false}]}"#
    private static func picker(_ value: State) -> [String: Any]? {
        guard ["model", "effort", "narrowEffort", "approval"].contains(value.kind) else { return nil }
        let json: String
        switch value.kind {
        case "approval": json = approvalJSON
        case "effort", "narrowEffort": json = effortJSON
        default: json = modelJSON
        }
        guard var root = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              var object = root["picker"] as? [String: Any] else { return nil }
        if var rows = object["rows"] as? [[String: Any]] {
            if value.kind == "approval", TalkLaunch.argument("-PocketStubApprovalLongRows") == "YES" {
                rows[0]["text"] = "Yes, allow this sample command to start the browser and check the example page. Review the temporary profile and limit the approval to this request."
                rows[1]["text"] = "No, keep this sample command paused while the example settings are reviewed. Leave the temporary profile untouched and return to this approval later."
            }
            for index in rows.indices { rows[index]["cursor"] = rows[index]["number"] as? Int == value.cursor }
            object["rows"] = rows
        }
        if value.kind == "narrowEffort" {
            object["body"] = ["Faster                    Smarter", "────────────────▲────────────────",
                              "low   medium   high   xhigh   max", "Ultracode off", "Tab to toggle"]
        }
        object.removeValue(forKey: "fingerprint")
        let data = (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data()
        object["fingerprint"] = SHA256.hash(data: data + Data(String(value.version).utf8)).map { String(format: "%02x", $0) }.joined()
        root["picker"] = object
        return object
    }
    /// Contract payloads for screens whose terminal footer could not be parsed.
    static func dialogFixture(_ scenario: String, version: Int = 0) -> [String: Any] {
        var root: [String: Any] = ["available": true, "ask": NSNull(), "fingerprint": NSNull(),
                                   "picker": NSNull(), "dialog": NSNull(), "pending": NSNull()]
        if scenario == "unansweredReview" {
            root["answerBlockedReason"] = "reviewUnanswered"
            root["requestId"] = "review-id"
            root["deliveryState"] = "unknown"
            root["canAnswer"] = false
            root["pending"] = ["source": "terminal", "questions": [
                ["question": "未回答の項目があります。左右のキーで戻ってください。", "options": []]]]
            root["dialog"] = ["kind": "unknown", "agent": "claude",
                              "lines": ["色: Not answered", "大きさ: Not answered", "❯ 1. Submit answers", "2. Cancel"],
                              "keys": ["up", "down", "left", "right", "esc", "tab"], "fingerprint": "review"]
            return root
        }
        let pendingScreen = TalkLaunch.argument("-PocketStubLongPending")
        let longQuestion = scenario == "pendingAsk" && ["YES", "cursor", "other"].contains(pendingScreen ?? "")
        if ["unknownDialog", "pendingAsk", "codexDialog"].contains(scenario) {
            var lines = scenario == "codexDialog"
                ? ["Choose a permission mode", "› 1. Read only", "2. Workspace write", "Esc to cancel"]
                : ["Change effort level?", "1. Yes, switch to high", "2. No, go back", "Esc to", "cancel"]
            if let count = Int(TalkLaunch.argument("-PocketStubDialogLines") ?? ""), (1...30).contains(count) {
                lines = (1...count).map { String(format: "Sample terminal row %02d", $0) }
            }
            if TalkLaunch.argument("-PocketStubDialogLongLine") == "YES", lines.count >= 2 {
                lines[max(0, lines.count - 8)] = String(repeating: "▔", count: 80)
                lines[lines.count - 1] = "❯ 2. Keep this screen"
            }
            if longQuestion {
                lines = ["秒ほどで、また時間を超えるおそれがあります。", "3. この回はここで止める",
                         "   結果を記録に残し、次の回で", "   時間の上限を決めます。",
                         (pendingScreen == "other" ? "❯ " : "") + "4. Type something else", "↑/↓ to navigate · enter to select · esc to cancel",
                         "──────────────────────────────────── 続きをお願いします"]
                if pendingScreen == "cursor" || pendingScreen == "other" {
                    let cursor = pendingScreen == "other" ? 4 : min(version + 1, 3)
                    if cursor == 3 { lines[1] = "❯ " + lines[1] }
                    lines = ["次の回も同じ条件で試験します。時間の上限をどうしますか？",
                             (cursor == 1 ? "❯ " : "") + "1. この組だけ 300 秒（推奨）",
                             "過去の最長時間に余裕を持たせます。ほかの組は 180 秒のままです。",
                             "変更後にもう一度、全体を通して確かめます。",
                             (cursor == 2 ? "❯ " : "") + "2. 準備だけを速くする",
                             "上限は 180 秒のままです。短くなるのは 5 秒ほどで、また時間を超えるおそれがあります。"]
                        + lines.dropFirst()
                }
            }
            let initialLines = lines
            if TalkLaunch.argument("-PocketStubDialogLineOnly") == "YES" {
                lines[0] = "Countdown \(30 - version) seconds"
            } else if version > 0 { lines[0] += " [\(version)]" }
            let fingerprintLines = TalkLaunch.argument("-PocketStubDialogLineOnly") == "YES" ? initialLines : lines
            let fingerprint = SHA256.hash(data: Data(fingerprintLines.joined(separator: "\n").utf8))
                .map { String(format: "%02x", $0) }.joined()
            root["dialog"] = ["kind": "unknown", "agent": scenario == "codexDialog" ? "codex" : "claude",
                              "lines": lines, "keys": ["up", "down", "left", "right", "enter", "esc", "tab"],
                              "fingerprint": fingerprint]
        }
        if longQuestion {
            var questions: [[String: Any]] = [
                ["header": "180 秒の上限",
                 "question": "今回の試験は、同じ組で 2 回とも制限時間の 180 秒を超えました。この組だけを測ると 165 秒で、ほかの組も続けて回すと 180 秒を超えます。以前は 90 秒ほどでしたが、入力を作り直してから時間が延びています。次の回も同じ条件で試験します。時間の上限をどうしますか？",
                 "multiSelect": TalkLaunch.argument("-PocketStubPendingMultiSelect") == "YES",
                 "options": [["label": "この組だけ 300 秒（推奨）", "description": "過去の最長時間に余裕を持たせます。ほかの組は 180 秒のままです。変更後にもう一度、全体を通して確かめます。"],
                             ["label": "準備だけを速くする", "description": "上限は 180 秒のままです。短くなるのは 5 秒ほどで、また時間を超えるおそれがあります。"],
                             ["label": "この回はここで止める", "description": "結果を記録に残し、次の回で時間の上限を決めます。"]]]]
            if TalkLaunch.argument("-PocketStubPendingPair") == "YES" {
                questions.insert(["question": "記録を残しますか？", "multiSelect": false,
                                  "options": [["label": "はい"], ["label": "いいえ"]]], at: 0)
            }
            root["pending"] = ["source": "transcript", "questions": questions]
        } else if ["pendingAsk", "pendingOnly"].contains(scenario) {
            root["pending"] = ["source": "transcript", "questions": [
                ["header": "進め方", "question": "サンプル企画の進め方を選んでください", "multiSelect": TalkLaunch.argument("-PocketStubPendingMultiSelect") == "YES",
                 "options": [["label": "確認する", "description": "資料を確認してから進める"],
                             ["label": "続ける", "description": "今の案で進める"]]]]]
        }
        return root
    }
    static func dialogJSON(_ scenario: String, version: Int = 0) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: dialogFixture(scenario, version: version),
                                                    options: .sortedKeys), as: UTF8.self)
    }
    static let approvalJSON = #"""
    {"picker":{"kind":"picker","agent":"claude","title":"コマンドの承認","notes":[
    "確認用ブラウザを起動する",
    "Start-Process -FilePath \"C:\\Program Files\\Example\\example.exe\"",
    "-ArgumentList '--headless=new','--user-data-dir=\"C:\\work\\example\\browser-",
    "check-profile\"','--remote-debugging-port=9225','--window-size=1365,900'",
    "-PassThru",
    "Ask rule PowerShell(Start-Process *) overrides auto mode for this command.",
    "Do you want to proceed?"],
    "rows":[{"number":1,"text":"Yes","cursor":true},{"number":2,"text":"No","cursor":false}],
    "actions":[{"key":"enter","label":"決定","text":"Enter to confirm"},{"key":"esc","label":"閉じる","text":"Esc to cancel"}],
    "keys":["up","down","enter","esc"]}}
    """#
    static func debugText(revision: Int) -> String {
        state.withLock { value in
            String(decoding: (try? JSONEncoder().encode(value.records)) ?? Data("[]".utf8), as: UTF8.self)
        }
    }
    static func answer(_ request: URLRequest) -> (status: Int, body: String, delay: Double)? {
        guard active, let path = request.url?.path else { return nil }
        let method = request.httpMethod ?? "GET"
        if path.hasSuffix("/api/skills") {
            if TalkLaunch.argument("-PocketStubSkills404") == "YES" { return (404, #"{"error":"notFound"}"#, 0) }
            return (200, skillsJSON, 0.05)
        }
        if TalkLaunch.argument("-PocketStubQuestionChild") == "YES", method == "GET" {
            if path.hasSuffix("/api/overview") {
                let tabs: [[String: Any]] = [
                    ["tabId": "stubparent1", "claudeSessionId": "stubparent1", "title": "親の会話", "role": "talk",
                     "agent": "claude", "status": "idle", "uiState": "idle", "screenObserved": true],
                    ["tabId": PocketStub.room, "claudeSessionId": PocketStub.room, "title": "回答が必要な子", "role": "work",
                     "parentTabId": "stubparent1", "agent": "claude", "status": "attention", "uiState": "waiting", "screenObserved": true],
                    ["tabId": "stubdone1", "claudeSessionId": "stubdone1", "title": "完了した会話", "role": "talk",
                     "agent": "claude", "status": "attention", "uiState": "done", "screenObserved": true]
                ]
                let body: [String: Any] = ["workspaces": [["id": "stubws", "name": "質問の試験", "panes": [["paneId": "stubpane", "tabs": tabs]]]]]
                return (200, String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self), 0.02)
            }
            if path.hasSuffix("/api/lines") {
                return (200, #"{"lines":{"stubroom1":{"turn":"in_turn","question":"色を選んでください"},"stubdone1":{"turn":"asking","question":"古い質問"}}}"#, 0.02)
            }
        }
        let ids = [PocketStub.room, "stubpty1"]
        let composerDesk = path.hasSuffix("/api/desk") && ["noReceipt", "partialReturn", "inspect"].contains(TalkLaunch.argument("-PocketStubAskFree") ?? "")
        guard composerDesk || ids.contains(where: { path.contains("/talk/" + $0) || path.contains("/term/" + $0) }) else { return nil }
        return state.withLock { value in
            let object = ((try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]) ?? [:]
            if method == "POST" {
                value.records.append(Record(route: path, body: String(decoding: request.httpBody ?? Data(), as: UTF8.self)))
            }
            func response(_ status: Int, _ body: [String: Any], delay: Double = 0.05) -> (Int, String, Double) {
                (status, String(decoding: try! JSONSerialization.data(withJSONObject: body, options: .sortedKeys), as: UTF8.self), delay)
            }
            if method == "GET", composerDesk {
                var lines = ["────────────", "❯ ", "────────────"]
                if TalkLaunch.argument("-PocketStubAskFree") == "partialReturn" { lines.append("Ask · Fruit") }
                switch TalkLaunch.argument("-PocketStubComposer") {
                case "review", "reviewChange":
                    let changed = TalkLaunch.argument("-PocketStubComposer") == "reviewChange" && value.version >= 2
                    let item = changed ? "行き先" : "飲み物"
                    let question = changed ? "どこに行きますか？" : "何を飲みますか？"
                    lines.insert(contentsOf: ["● 操作の見本", "Ask · " + item, question], at: 0)
                    value.version += 1
                case "answer":
                    lines.insert(contentsOf: ["● How to use the app", "  Press Esc to cancel the search.", ""], at: 0)
                case "options":
                    lines.insert(contentsOf: ["────────────", "Ask · Fruit", "Pick 12?", "❯ 1. Apple"], at: 0)
                case "queue": lines[1] = "❯ Press up to edit queued messages"
                default: break
                }
                let tab: [String: Any] = ["tabId": "tab", "paneId": "pane", "terminalSessionId": "stubpty1",
                                          "claudeSessionId": PocketStub.room, "agent": "claude",
                                          "status": "idle", "uiState": "idle", "screenObserved": true]
                let pane: [String: Any] = ["id": "pane", "activeTabId": "tab", "pcFocused": true, "tabs": [tab]]
                let workspace: [String: Any] = ["id": "ws", "name": "Work", "layoutExact": true, "columns": [], "panes": [pane]]
                let zoom: [String: Any] = ["kind": "lines", "lines": lines, "tabId": "tab",
                                           "rev": "one", "stale": false, "changed": true]
                return response(200, ["generatedAt": Date().timeIntervalSince1970 * 1000, "mycmuxConnected": true,
                                      "feedConnected": true, "screenKind": "lines", "workspaces": [], "workspace": workspace, "zoom": zoom])
            }
            // Free-text answers (2026-11-18). `-PocketStubAskFree` is the mode:
            // allowed | rotate (a new fingerprint on every read) | off | draft | review | left.
            if let mode = TalkLaunch.argument("-PocketStubAskFree"), path.hasSuffix("/ask") {
                if mode == "inspect" { return response(200, ["available": true]) }
                if ["lateReceipt", "manualReceipt", "noReceipt", "conversationUnavailable", "missingTalk",
                    "missingTalkConflict", "heldDialog", "closedHistory", "slowPost", "heldPC", "leftPC",
                    "unverifiedID", "partialReturn", "nextReceipt", "interrupted"].contains(mode) {
                    if method == "POST" {
                        value.questionStep = 1
                        if mode == "conversationUnavailable" || mode == "missingTalkConflict" {
                            return response(409, ["error": "askChanged"])
                        }
                        if mode == "leftPC" { return response(502, ["error": "askFreeTextLeft", "deliveryState": "unknown"]) }
                        if mode == "unverifiedID" { return response(200, ["result": "delivered"]) }
                        return response(502, ["error": "askNotDelivered"])
                    }
                    if value.questionStep == 0 {
                        var options: [[String: Any]] = [["index": 1, "role": "option", "label": "青"],
                                                       ["index": 2, "role": "option", "label": "赤"]]
                        if mode == "leftPC" { options.append(["index": 3, "role": "typeSomething", "label": "Type something."]) }
                        let ask: [String: Any] = ["kind": "question", "question": "色を選んでください",
                                                  "multi_select": false, "options": options]
                        var frame: [String: Any] = ["available": true, "ask": ask, "fingerprint": "first",
                                                    "freeTextAllowed": mode == "leftPC", "requestId": "request-a", "canAnswer": true]
                        if mode == "interrupted" { frame["deliveryState"] = "notSent" }
                        return response(200, frame)
                    }
                    if mode == "conversationUnavailable" || mode == "missingTalkConflict" {
                        let pending = ["source": "terminal", "questions": [
                            ["question": "現在のタブと会話を確認できません。状態を取り直してください。", "options": []]]] as [String: Any]
                        return response(200, ["available": true, "ask": NSNull(), "fingerprint": NSNull(),
                                              "requestId": NSNull(), "canAnswer": false, "pending": pending,
                                              "answerBlockedReason": "conversationUnavailable"])
                    }
                    if ["heldDialog", "heldPC", "leftPC"].contains(mode) {
                        let dialog: [String: Any] = ["kind": "unknown", "agent": "claude", "fingerprint": "held",
                            "keys": ["up", "down", "left", "right", "esc", "tab"],
                            "lines": ["色を選んでください", "❯ 1. 青", "  2. 赤", "enter to select"]]
                        let pending: [String: Any] = ["source": "terminal", "questions": [
                            ["question": "回答を重ねて送らず、状態を取り直してください。", "options": []] as [String: Any]]]
                        var held: [String: Any] = ["available": true, "dialog": dialog, "canAnswer": false, "pending": pending,
                                                   "requestId": "request-a", "answerBlockedReason": "answerHistoryChanged"]
                        if mode != "heldDialog" {
                            held["deliveryState"] = "unknown"
                            held["pcRequired"] = true
                        }
                        return response(200, held)
                    }
                    if mode == "nextReceipt" {
                        let ask: [String: Any] = ["kind": "single", "question": "大きさを選んでください",
                            "options": [["index": 1, "role": "option", "label": "大"], ["index": 2, "role": "option", "label": "小"]]]
                        return response(200, ["available": true, "canAnswer": true, "requestId": "request-b",
                            "deliveryState": "next", "fingerprint": "second", "ask": ask,
                            "lastAnswer": ["requestId": "request-a", "result": "delivered"]])
                    }
                    if mode == "closedHistory" {
                        let pending: [String: Any] = ["source": "terminal", "questions": [
                            ["question": "この質問は終了しました。", "options": []] as [String: Any]]]
                        return response(200, ["available": true, "canAnswer": false, "answerBlockedReason": "questionClosed",
                                              "pending": pending, "lastAnswer": ["requestId": "request-a", "result": "delivered"]])
                    }
                    defer { value.questionStep += 1 }
                    if ["noReceipt", "unverifiedID", "partialReturn"].contains(mode) { return response(200, ["available": true]) }
                    if mode == "manualReceipt", value.questionStep <= 4 { return response(200, ["available": true]) }
                    return response(200, ["available": true, "ask": NSNull(),
                                          "lastAnswer": ["requestId": "request-a", "result": "delivered"]])
                }
                if method == "POST" {
                    if mode == "left" { return response(502, ["error": "askFreeTextLeft"]) }
                    if mode == "vim" { return response(409, ["error": "askFreeTextVim"]) }
                    value.questionStep += 1
                    return response(200, ["result": "delivered"])
                }
                if value.questionStep > 0 {
                    return response(200, ["available": true, "ask": NSNull(), "fingerprint": NSNull(), "picker": NSNull()])
                }
                // `rotate` changes the fingerprint on the first reads only, so the card is rebuilt
                // under the typed text and then holds still long enough to be pressed.
                // `rotateall` never stops, to rebuild the card again and again.
                if mode != "rotate" || value.version < 3 { value.version += 1 }
                var options: [[String: Any]] = [
                    ["index": 1, "role": "option", "label": "青"], ["index": 2, "role": "option", "label": "赤"],
                    ["index": 3, "role": "typeSomething", "label": "Type something."],
                    ["index": 4, "role": "chatAbout", "label": "Chat about this"]]
                var ask: [String: Any] = ["kind": "question", "question": "色を選んでください", "multi_select": false]
                if mode == "draft" { options[2]["draft"] = "PCで書きかけ" }
                if mode == "review" {
                    ask = ["kind": "review", "question": "Review your answers", "review_answers": ["色": "青"]]
                    options = [["index": 1, "role": "submit", "label": "Submit answers"],
                               ["index": 2, "role": "cancel", "label": "Cancel"]]
                }
                ask["options"] = options
                return response(200, ["available": true, "ask": ask,
                                      "fingerprint": ["rotate", "rotateall"].contains(mode) ? "askfree-\(value.version)" : "askfree-1",
                                      "freeTextAllowed": ["allowed", "rotate", "rotateall", "left", "vim"].contains(mode),
                                      "picker": NSNull()])
            }
            if TalkLaunch.argument("-PocketStubQuestionFlow") == "YES", path.hasSuffix("/ask") {
                if method == "POST" {
                    value.questionStep += 1
                    value.working = value.questionStep >= 3
                    return response(200, ["result": value.working ? "delivered" : "advanced"])
                }
                let question: Any
                switch value.questionStep {
                case 0:
                    question = ["kind": "tabbed", "header": "色", "question": "色を選んでください", "multi_select": true,
                                "options": [["index": 1, "role": "option", "label": "青"], ["index": 2, "role": "option", "label": "赤"]]]
                case 1:
                    question = ["kind": "tabbed", "header": "大きさ", "question": "大きさを選んでください", "multi_select": false,
                                "options": [["index": 1, "role": "option", "label": "大"], ["index": 2, "role": "option", "label": "小"]]]
                case 2:
                    question = ["kind": "review", "question": "回答の確認", "review_answers": ["色": "青, 赤", "大きさ": "大"]]
                default:
                    question = NSNull()
                }
                return response(200, ["available": true, "ask": question,
                                      "fingerprint": question is NSNull ? NSNull() : "flow-\(value.questionStep)", "picker": NSNull()])
            }
            if path.hasSuffix("/ask"), method == "POST" {
                value.question = false
                return response(200, ["result": "delivered"])
            }
            if path.hasSuffix("/ask"), method == "GET" {
                if TalkLaunch.argument("-PocketStubDialogClosesAfterResult") == "YES", let resultAt = value.resultAt,
                   ProcessInfo.processInfo.systemUptime - resultAt >= 4 {
                    // A simulated PC closes only after the result can be observed above the composer.
                    value.kind = ""
                }
                if ["unknownDialog", "pendingAsk", "pendingOnly", "codexDialog", "unansweredReview"].contains(value.kind) {
                    if TalkLaunch.argument("-PocketStubDialogLineOnly") == "YES" { value.version += 1 }
                    return response(200, dialogFixture(value.kind, version: value.version))
                }
                let ask: Any = value.question
                    ? ["kind": "question", "question": "Synthetic choice", "multi_select": false,
                       "options": [["index": 1, "role": "option", "label": "Synthetic option"]]] : NSNull()
                return response(200, ["available": true, "ask": ask,
                                      "fingerprint": ask is NSNull ? NSNull() : "stub-question",
                                      "picker": picker(value).map { $0 as Any } ?? NSNull()])
            }
            if path.hasSuffix("/key"), method == "POST" {
                if ["unknownDialog", "pendingAsk", "codexDialog"].contains(value.kind) {
                    if TalkLaunch.argument("-PocketStubDialogKeyFailure") == "YES" {
                        value.changed = true
                        value.resultAt = ProcessInfo.processInfo.systemUptime
                        return response(503, ["error": "unavailable"])
                    }
                    if TalkLaunch.argument("-PocketStubDialogChanged") == "YES" && !value.changed {
                        value.changed = true; value.version += 1
                        value.resultAt = ProcessInfo.processInfo.systemUptime
                        return response(409, ["error": "dialogChanged"])
                    }
                    let key = object["key"] as? String ?? ""
                    if ["enter", "esc"].contains(key) { value.kind = "" }
                    else if TalkLaunch.argument("-PocketStubDialogToPicker") == "YES" { value.kind = "model" }
                    else { value.version += 1 }
                    let current = dialogFixture(value.kind, version: value.version)
                    return response(200, ["sent": true, "key": key,
                                          "picker": picker(value).map { $0 as Any } ?? NSNull(),
                                          "dialog": current["dialog"] ?? NSNull()],
                                    delay: Double(TalkLaunch.argument("-PocketStubSelectPostDelay") ?? "") ?? 0.05)
                }
                if TalkLaunch.argument("-PocketStubPickerChanged") == "YES" && !value.changed {
                    value.changed = true; value.version += 1
                    return response(409, ["error": "pickerChanged"])
                }
                let key = object["key"] as? String ?? ""
                if value.question || (TalkLaunch.argument("-PocketStubQuestionFlow") == "YES" && value.questionStep < 3) {
                    return response(409, ["error": "askOpen"])
                }
                // Contract v1.3: stale card keys must never become an interrupt.
                if picker(value) == nil && object["fingerprint"] != nil {
                    return response(409, ["error": "dialogChanged"])
                }
                if picker(value) == nil && key == "esc" {
                    if TalkLaunch.argument("-PocketStubNotWorking") == "YES" || !value.working {
                        return response(409, ["error": "notWorking"])
                    }
                    value.working = false
                    return response(200, ["sent": true, "key": key, "picker": NSNull()])
                }
                if ["s", "enter", "esc"].contains(key) { value.kind = "" }
                else { value.version += 1 }
                return response(200, ["sent": true, "key": key, "picker": picker(value).map { $0 as Any } ?? NSNull()],
                                delay: Double(TalkLaunch.argument("-PocketStubSelectPostDelay") ?? "") ?? 0.05)
            }
            if path.hasSuffix("/picker/select"), method == "POST" {
                value.cursor = object["number"] as? Int ?? value.cursor
                value.version += 1
                return response(200, ["moved": true, "picker": picker(value).map { $0 as Any } ?? NSNull()])
            }
            if path.hasSuffix("/send"), method == "POST" {
                if TalkLaunch.argument("-PocketStubReplaceTarget") == "YES", !value.changed {
                    value.changed = true
                    return response(409, ["error": "targetChanged"])
                }
                if ["unknownDialog", "pendingAsk", "codexDialog"].contains(value.kind) {
                    return response(409, ["error": "selectionOpen", "kind": "dialog"])
                }
                if TalkLaunch.argument("-PocketStubOpenedDialog") == "YES" {
                    value.kind = "unknownDialog"
                    if TalkLaunch.argument("-PocketStubDialogClosesAfterResult") == "YES" {
                        value.resultAt = ProcessInfo.processInfo.systemUptime
                    }
                    return response(200, ["result": "delivered", "seat": "ready", "opened": "dialog"])
                }
                if TalkLaunch.argument("-PocketStubSelection409") == "YES" || picker(value) != nil {
                    value.kind = "model"
                    return response(409, ["error": "selectionOpen", "kind": "picker"])
                }
                let text = object["text"] as? String ?? ""
                if TalkSlashCatalog.command(in: text) == "/model" { value.kind = "model" }
                if TalkSlashCatalog.command(in: text) == "/effort" { value.kind = "effort" }
                PocketStub.received.withLock { $0.append(text) }
                return response(200, ["result": "delivered", "seat": value.working ? "working" : "ready"])
            }
            // The second synthetic Claude seat also uses the existing transcript wait API.
            // Codex keeps its pane-aware reply in PocketStub.codexAnswer.
            if method == "GET", path.hasSuffix("/talk/stubpty1/wait"), TalkLaunch.argument("-PocketStubAgent") != "codex" {
                return response(200, ["events": [], "changed": false], delay: max(PocketStub.getDelay, 5))
            }
            if method == "GET", ids.contains(where: { path.hasSuffix("/talk/" + $0) }) {
                if TalkLaunch.argument("-PocketStubAskFree")?.hasPrefix("missingTalk") == true {
                    return response(503, ["error": "bridgeUnavailable"])
                }
                if TalkLaunch.argument("-PocketStubReplaceTarget") == "YES" {
                    let id = request.url!.lastPathComponent
                    let target: [String: Any] = ["sessionId": id, "tabId": value.changed ? "tab-B" : "tab-A",
                        "agent": "codex", "epoch": value.changed ? 8 : 7, "conversationId": "chat-A"]
                    return response(200, ["title": "資料の整理", "agent": "codex", "agentSessionId": "chat-A",
                        "terminalSessionId": id, "status": "idle", "canSend": true, "screenObserved": true,
                        "source": "terminal", "lines": ["› ", "Context 80% left · Ready"],
                        "events": [], "atStart": true, "terminalTarget": target])
                }
                if TalkLaunch.argument("-PocketStubUnreadableInput") == "YES" {
                    return response(200, ["title": "資料の整理", "agent": "claude", "terminalSessionId": "stubpty1",
                        "status": "idle", "canSend": true, "screenObserved": true, "source": "terminal",
                        "events": [], "atStart": true, "lines": ["────────────", "❯ ", "画面を更新しています"]])
                }
                let codex = TalkLaunch.argument("-PocketStubAgent") == "codex"
                let composer = TalkLaunch.argument("-PocketStubComposer")
                let waiting = composer == "waiting"
                let changed = composer == "reviewChange" && value.version >= 2
                let example = changed ? "行き先\nどこに行きますか？" : "飲み物\n何を飲みますか？"
                let answer: [[String: Any]] = ["review", "reviewChange"].contains(composer ?? "") ? [
                    ["role": "assistant", "cursor": 1, "text": "操作の見本\nAsk · " + example]
                ] : composer == "answer" ? [
                    ["role": "assistant", "cursor": 1, "text": "How to use the app\nPress Esc to cancel the search."]
                ] : []
                return response(200, ["title": "Synthetic selection", "agent": codex ? "codex" : "claude",
                    "status": waiting ? "attention" : (value.working ? "working" : "idle"),
                    "uiState": waiting ? "waiting" : (value.working ? "working" : "idle"), "canSend": true, "screenObserved": true,
                    "source": TalkLaunch.argument("-PocketStubSelectSource") ?? "transcript", "atStart": true,
                    "events": TalkLaunch.argument("-PocketStubDialogHistory") == "YES" ? (1...12).map { index in
                        ["role": index.isMultiple(of: 2) ? "assistant" : "user", "cursor": index,
                         "ts": "2026-11-07T00:00:00Z", "text": "サンプル企画の履歴 \(index)。" + String(repeating: "資料を確認します。", count: 6)] as [String: Any]
                    } : answer,
                    "lines": ["Synthetic terminal screen"], "pane": ["workspaceId": "ws", "paneId": "pane", "activeTabId": "tab"],
                    "terminalSessionId": codex || ["noReceipt", "partialReturn", "inspect"].contains(TalkLaunch.argument("-PocketStubAskFree") ?? "") ? "stubpty1" : NSNull(),
                    "agentSessionId": codex ? "stubagent1" : NSNull()])
            }
            return nil
        }
    }
}
