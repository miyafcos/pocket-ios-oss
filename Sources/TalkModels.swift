import Foundation

struct TalkEvent: Codable, Equatable, Sendable {
    var role: String
    var ts: String?
    var text: String
    var toolCount: Int
    var cursor: Int?
    init(role: String, ts: String? = nil, text: String = "", toolCount: Int = 0, cursor: Int? = nil) {
        self.role = role; self.ts = ts; self.text = text; self.toolCount = toolCount; self.cursor = cursor
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        ts = try c.decodeIfPresent(String.self, forKey: .ts)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        toolCount = max(0, try c.decodeIfPresent(Int.self, forKey: .toolCount) ?? 0)
        if let value = try? c.decode(Int.self, forKey: .cursor) { cursor = value }
        else { cursor = (try? c.decode(String.self, forKey: .cursor)).flatMap(Int.init) }
    }
    private enum CodingKeys: String, CodingKey { case role, ts, text, toolCount, cursor }
    // The timeline cache writes events back out; the reader above stays tolerant.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(ts, forKey: .ts)
        try c.encode(text, forKey: .text)
        try c.encode(toolCount, forKey: .toolCount)
        try c.encodeIfPresent(cursor, forKey: .cursor)
    }
    // The original body is copied verbatim. Canonical equivalence would let
    // overlap trimming, a retained row or a context menu keep the prior bytes.
    static func == (a: Self, b: Self) -> Bool {
        a.cursor == b.cursor && a.role == b.role && a.ts == b.ts && a.toolCount == b.toolCount
            && a.text.utf8.count == b.text.utf8.count && a.text.utf8.elementsEqual(b.text.utf8)
    }
    var isToolOnly: Bool { role == "assistant" && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && toolCount > 0 }
    // Immutable, Sendable styles shared by the timeline and activity timestamps.
    private static let seconds = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    var date: Date? {
        guard let ts else { return nil }
        return (try? Self.fractional.parse(ts)) ?? (try? Self.seconds.parse(ts))
    }
    var stableKey: String {
        if let cursor { return "cursor:\(cursor)" }
        return [role, ts ?? "", String(toolCount), text].map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }
}
struct TalkSessionStatus: Decodable, Sendable {
    var model: String?
    var effort: String?
    var contextTokens: Int?
    var at: String?
    var chip: String { chip(mark: nil) }
    private func chip(mark: String?) -> String {
        [model.map { AppIdentity.model($0, mark: mark) }, effort]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    static func preferred(_ previous: Self?, _ incoming: Self?) -> Self? {
        guard let incoming else { return previous }
        if let before = TalkActivity.date(previous?.at) {
            guard let after = TalkActivity.date(incoming.at), after >= before else { return previous }
        }
        return incoming
    }
    static func modelName(_ raw: String) -> String {
        AppIdentity.model(raw)
    }
    var line: String { line(mark: nil) }
    func line(mark: String?) -> String {
        let chip = chip(mark: mark)
        return [chip.isEmpty ? nil : chip, contextTokens.flatMap { $0 < 0 ? nil : $0 < 1000 ? "\($0)" : "\(($0 + 500) / 1000)k" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
/// Evidence about the transcript in one room. Never use remembered fields
/// for a write: the current response alone supplies its exact expectations.
struct TalkConversationIdentity: Codable, Equatable, Sendable {
    enum Match { case same, different, unknown }

    let agent: String?
    let sessionID: String?
    let process: String?

    init(agent: String? = nil, sessionID: String? = nil, process: String? = nil) {
        func known(_ value: String?) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        self.agent = known(agent)
        self.sessionID = known(sessionID)
        self.process = known(process)
    }

    func match(_ other: Self) -> Match {
        func conflict(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b else { return false }
            return a != b
        }
        if conflict(agent, other.agent) || conflict(sessionID, other.sessionID)
            || conflict(process, other.process) { return .different }
        guard let agent, agent == other.agent, process == other.process else { return .unknown }
        // A Claude transcript is addressed by this room's URL itself. Its GET
        // and relay copy both omit the optional agent session field.
        if agent == "claude", sessionID == nil, other.sessionID == nil { return .same }
        return sessionID != nil && sessionID == other.sessionID ? .same : .unknown
    }

    func learning(_ incoming: Self) -> Self {
        if match(incoming) == .different { return incoming }
        return Self(agent: incoming.agent ?? agent, sessionID: incoming.sessionID ?? sessionID,
                    process: incoming.process ?? process)
    }
}

struct TalkAgyIdentity: Equatable, Sendable {
    let sessionID: String?
    let process: String?

    func addingExpectedFields(to body: Data) throws -> Data {
        guard var fields = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw TalkWriteError.forbidden
        }
        fields["expectedAgentSessionId"] = sessionID.map { $0 as Any } ?? NSNull()
        fields["expectedAgentProcess"] = process.map { $0 as Any } ?? NSNull()
        return try JSONSerialization.data(withJSONObject: fields)
    }

    static func wasRejected(_ error: Error) -> Bool {
        switch error {
        case TalkWriteError.response(409, "agyConversationChanged"),
             TalkWriteError.serverResponse(409, "agyConversationChanged", _, _): true
        default: false
        }
    }
}

/// Only a full window, a cursorless first wait or a before page can
/// describe the start of history. Older servers used the token alone.
struct TalkHistoryHead: Equatable, Sendable {
    let before: String?
    let atStart: Bool
    var missingBoundary: Bool { !atStart && before == nil }

    init(nextBefore: String?, atStart: Bool?) {
        let token = nextBefore.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        before = token
        self.atStart = atStart ?? (token == nil)
    }
}

// The target is returned by the PC. Never construct a replacement from a
// newer tab, the conversation cache or a retry's current destination.
struct TalkTerminalTarget: Codable, Equatable, Sendable {
    let sessionId: String
    let tabId: String
    let conversationId: String
    let agent: String
    let epoch: Int

    func matches(_ session: String?, conversation: String? = nil) -> Bool {
        agent == "codex" && epoch >= 0 && Destination.validID(sessionId) && sessionId == session
            && Destination.validID(tabId) && !conversationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (conversation == nil || conversationId == conversation)
    }
    func adding(to data: Data, session: String) throws -> Data {
        guard matches(session), var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TalkWriteError.forbidden
        }
        body["terminalTarget"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self))
        return try JSONSerialization.data(withJSONObject: body)
    }
    var summary: String { "Codex　端末 \(sessionId)　タブ \(tabId)\n会話 \(conversationId)（世代 \(epoch)）" }
    fileprivate static let invalid = Self(sessionId: "", tabId: "", conversationId: "", agent: "", epoch: -1)
}

private extension KeyedDecodingContainer {
    // Only an absent field is the legacy contract. Keep reading malformed
    // rooms, but close their write controls rather than reusing an old target.
    func decodeIfPresent(_ type: TalkTerminalTarget.Type, forKey key: Key) throws -> TalkTerminalTarget? {
        guard contains(key) else { return nil }
        return (try? decode(type, forKey: key)) ?? .invalid
    }
}

struct TalkResponse: Decodable, Sendable {
    var title: String?
    var agent: String?
    var status: String?
    var agentStatusStale: Bool?
    var screenObserved: Bool?
    var terminalSessionId: String?
    var agentSessionId: String?
    var canSend: Bool?
    var events: [TalkEvent]
    var source: String?
    var nextBefore: String?
    var atStart: Bool?
    var sessionStatus: TalkSessionStatus?
    var lines: [String]?
    // Only on `?after=` pages from a server that supports them.
    var hasMore: Bool?
    var activity: TalkActivity?
    var startedAt: String?
    var uiState: String? = nil
    var appKind: String? = nil
    var canUpload: Bool? = nil
    var canInterrupt: Bool? = nil
    var reason: String? = nil
    var agentProcess: String? = nil
    var terminalTarget: TalkTerminalTarget? = nil
    var targetValid: Bool {
        guard let terminalTarget else { return true }
        return agent == "codex" && terminalTarget.matches(terminalSessionId, conversation: agentSessionId)
    }

    var conversation: TalkConversationIdentity {
        TalkConversationIdentity(agent: agent, sessionID: agentSessionId, process: agentProcess)
    }
    var head: TalkHistoryHead { TalkHistoryHead(nextBefore: nextBefore, atStart: atStart) }
    var agyIdentity: TalkAgyIdentity? {
        agent == "agy" ? TalkAgyIdentity(sessionID: agentSessionId, process: agentProcess) : nil
    }
    private var hasCapabilities: Bool {
        agent != "agy" || (canSend != nil && canUpload != nil && canInterrupt != nil)
    }
    var offersSend: Bool { hasCapabilities && canSend == true }
    var offersUpload: Bool { hasCapabilities && (canUpload ?? true) }
    var offersInterrupt: Bool { hasCapabilities && (canInterrupt ?? (canSend == true)) }
}
// A wait issued without any cursor returns the latest page. Decode its
// optional head alongside the ordinary wait fields without rereading events.
struct TalkWaitPage: Decodable, Sendable {
    let value: TalkWaitResponse
    let head: TalkHistoryHead
    private enum CodingKeys: String, CodingKey { case nextBefore, atStart }
    init(from decoder: Decoder) throws {
        value = try TalkWaitResponse(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        head = TalkHistoryHead(nextBefore: try? c.decode(String.self, forKey: .nextBefore),
                               atStart: try? c.decode(Bool.self, forKey: .atStart))
    }
}
struct TalkReservations: Decodable, Sendable { var reservations: [TalkReservation] }
struct TalkReservation: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var text: String
    var status: String
    var createdAt: String?
    var reserveReason: String? = nil
    var reason: String? = nil
    var updatedAt: String? = nil
}
// GET /term reads the current keyboard. A transcript page can have no lines
// at all, and canSend in GET /talk only describes the room's capabilities.
// The talk endpoint includes the actual lines only without a transcript.
// With a transcript, use its pane to ask the desk for the same tab. /term
// deliberately excludes terminals that have a Claude conversation ID.
struct TalkComposerScreen: Decodable, Sendable {
    struct Pane: Decodable, Sendable {
        let workspaceId: String
        let paneId: String
        let activeTabId: String?
    }
    let talk: TalkResponse
    let pane: Pane?

    private enum Fields: CodingKey { case pane }
    init(from decoder: Decoder) throws {
        talk = try TalkResponse(from: decoder)
        pane = try decoder.container(keyedBy: Fields.self).decodeIfPresent(Pane.self, forKey: .pane)
    }

    var waiting: Bool { talk.status == "attention" && talk.uiState == "waiting" }

    // Permission to inspect a frame is not permission to type into it.
    static func canInspect(status: String?, uiState: String?, observed: Bool?, stale: Bool?) -> Bool {
        guard observed != false, stale != true, let status else { return false }
        if status == "attention" { return uiState == "done" || (uiState == "waiting" && observed == true) }
        guard ["idle", "working", "done"].contains(status) else { return false }
        return uiState.map { ["idle", "working", "done"].contains($0) } ?? true
    }

    func tab(in desk: DeskPayload, for sessionID: String) -> SessionRow? {
        guard let pane, desk.mycmuxConnected, desk.feedConnected, let workspace = desk.workspace,
              workspace.id == pane.workspaceId, let terminal = talk.terminalSessionId else { return nil }
        let codex = talk.agent == "codex"
        let matches = workspace.panes.flatMap { part in
            part.tabs.filter { (!codex && $0.row.claudeSessionId == sessionID) || $0.row.terminalSessionId == terminal }
                .map { (part.id, $0.row) }
        }
        guard matches.count == 1, let (part, row) = matches.first,
              part == pane.paneId, row.claudeSessionId == (codex ? nil : sessionID), row.terminalSessionId == terminal,
              let tab = row.tabId, Destination.validID(tab), row.agent == talk.agent,
              talk.terminalTarget == nil || talk.terminalTarget?.tabId == tab,
              row.linkable != false, row.duplicateId != true, row.stale != true,
              Self.canInspect(status: row.status, uiState: row.uiState,
                              observed: row.screenObserved, stale: row.agentStatusStale) else { return nil }
        return row
    }

    enum PromptIssue: Error, Equatable {
        case review(Review)
        case target, unreadable, question, draft, record, connection, feed, expired, changed
        var explanation: String {
            switch self {
            case .review(let review): review.reason
            case .target: "送信先が変わりました。PC で今の会話を確かめてください。"
            case .unreadable: "入力欄の状態を確かめられませんでした。PC の画面を確かめてください。"
            case .question: "入力欄に質問が残っています。PC で回答してください。"
            case .draft: "PC に書きかけの文があります。入力欄を確かめてください。"
            case .record: "PC に質問が残っています。質問カードで回答してください。カードがないときは PC で確認してください。"
            case .connection: "PC に接続できませんでした。接続を確かめてください。"
            case .feed: "PC の画面を取得できませんでした。接続を確かめてください。"
            case .expired: "確認に時間がかかっています。PC の状態を確かめてください。"
            case .changed: "確認中に画面が変わりました。PC の入力欄を確かめてください。"
            }
        }
    }
    static func rows(in screen: DeskSnapshot?, tab: String) throws -> [String] {
        guard let screen, screen.tabId == tab, screen.changed, !screen.stale, screen.reason == nil,
              screen.atBottom != false, screen.alternateScreen != true, let lines = screen.lines else {
            throw PromptIssue.unreadable
        }
        switch lines {
        case .text(let rows):
            guard screen.kind == "lines" else { throw PromptIssue.unreadable }
            return rows
        case .cells(let rows):
            guard screen.kind == "cells", screen.atBottom == true, screen.scrollbackLines == 0,
                  screen.rows == rows.count, let width = screen.cols, (1...4096).contains(width) else {
                throw PromptIssue.unreadable
            }
            return try rows.map { row in
                var line = "", column = 0
                for cell in row {
                    guard cell.col >= column, cell.col < width, cell.width <= width - cell.col else { throw PromptIssue.unreadable }
                    // A blank run is a column gap in sparse cells. Losing
                    // its width can flatten a tabbed question into prose.
                    if cell.col > column { line += String(repeating: " ", count: cell.col - column) }
                    line += cell.text
                    column = cell.col + cell.width
                }
                return line
            }
        }
    }

    // Keep what was actually read, including the output. A new row during a
    // redraw matters even if the text between the two rules is still empty.
    struct Frame: Equatable, Sendable {
        let lines: [String]
        let input: Int
        let queueHint: Bool
        let reason: String?

        func agrees(with other: Self) -> Bool {
            if self == other { return true }
            // A queue hint can appear/disappear without a keystroke.
            guard input == other.input, queueHint != other.queueHint, reason == other.reason,
                  (queueHint ? other : self).lines[input].trimmingCharacters(in: .whitespaces) == "❯"
            else { return false }
            return lines.prefix(input) == other.lines.prefix(input)
                && lines.dropFirst(input + 1) == other.lines.dropFirst(input + 1)
        }
    }

    struct Capture: Equatable, Sendable {
        let frame: Frame
        let workspace: String?
        let pane: String?
        let tab: String?
        let terminal: String
        let source: String?
        let waiting: Bool
    }

    struct Review: Equatable, Sendable {
        let capture: Capture
        let readAt: Date
        let reason: String
    }

    static func hasEmptyPrompt(_ lines: [String]) -> Bool {
        (try? prompt(lines, emptyHistory: true)) != nil
    }

    private static func rule(_ line: String) -> Bool {
        guard let first = line.first, "─━═┄┅┈┉╌╍".contains(first) else { return false }
        return line.count >= 3 && line.allSatisfy { $0 == first }
    }

    private static func statusLine(_ line: String) -> Bool {
        // Only below the lower rule. Never accept arbitrary continuation
        // text after a prompt or use an old empty frame higher in the pane.
        let patterns = [
            #"^(?:-- (?:INSERT|NORMAL) --\s*)?(?:[⏵⏸⏩⏴▶►]+\s*)?(?:auto mode|manual mode|plan mode|accept edits|bypass permissions) on(?: \(shift\+tab to cycle\))?(?:\s*·\s*←(?:\s*\d+ agents?)?)?$"#,
            #"^-- (?:INSERT|NORMAL) --$"#,
            #"^-- INSERT --\s*⏵⏵ auto mode(?: on \(shift\+tab to cycle\)\s+Not logged in · Run /login)?$"#,
            #"^Not logged in · Run /login$"#,
            #"^(?:Opus|Sonnet|Haiku|Claude)\b[^│]*│[^│]*│\s*CTX \d+%[^│]*│.*$"#,
            #"^(?:\d+h [^│]*│\s*)?sess [^│]*│\s*sid [a-z0-9-]+$"#,
            #"^(?:\? for shortcuts|Thinking(?:\.\.\.|…)|[◐◑◒◓]\s+\w+ · /effort)$"#
        ]
        return patterns.contains { line.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func cursor(_ line: String) -> Bool {
        line.range(of: #"^[┃│╭╰\s]*[❯›]\s*\d+[.)]"#, options: .regularExpression) != nil
    }

    private static func heading(_ line: String) -> Bool {
        let value = line.trimmingCharacters(in: CharacterSet(charactersIn: " ┃│╭╰"))
        return value.range(of: #"^(?:Ask(?:$|\s*[·•]|\t|  )|AskUserQuestion\(|[☐☑])"#,
                           options: [.regularExpression, .caseInsensitive]) != nil
    }

    // Work up from the input to the nearest group of rows. A paragraph
    // break separates an earlier example from later output. It does not
    // separate the rows of a framed question or its numbered choices.
    private static func attached(_ rows: ArraySlice<String>) -> ArraySlice<String> {
        guard let end = rows.lastIndex(where: { !$0.isEmpty }) else { return rows }
        let visible = rows[...end]
        guard let gap = visible.lastIndex(of: "") else { return visible }
        let lower = visible[(gap + 1)...]
        let upper = visible[..<gap]
        if let divider = upper.lastIndex(where: rule), upper[divider...].contains(where: heading) {
            return visible[divider...]
        }
        // A question heading can be separated from its question by a
        // blank row. Keep an unfinished heading with the text beneath it.
        if let title = upper.lastIndex(where: heading), !upper[title...].contains(where: cursor),
           upper[title].trimmingCharacters(in: CharacterSet(charactersIn: " ┃│╭╰")).lowercased().hasPrefix("ask") {
            return visible[title...]
        }
        if lower.first?.range(of: #"^[┃│\s]*\d+[.)]"#, options: .regularExpression) != nil
            || lower.contains(where: cursor) { return visible }
        return lower
    }

    // Only inspect controls adjoining the current input. Ordinary output
    // need not agree with a transcript (wrapping, style, crop and 2,000
    // character truncation are independent of the state of the composer).
    private static func adjacentPanel(_ above: ArraySlice<String>, original: [String],
                                      latest: TalkEvent?, terminalOnly: Bool, waiting: Bool) throws -> String? {
        func output(_ row: String) -> Bool { row.hasPrefix("● ") || row.hasPrefix("⏺ ") }
        let boundary = above.lastIndex(where: output)
        let answerRows = above[(boundary.map { $0 + 1 } ?? above.startIndex)...]
        let tail = attached(answerRows)
        let block: [String] = tail.filter { !$0.isEmpty }
        let gap = above.last?.isEmpty == true
        let answer = latest?.role == "assistant" ? latest?.text : nil
        // Match an entire quoted panel or none of it. In particular, never
        // consume a matching title independently from the question/options.
        func quoted() -> Bool {
            guard let boundary, let answer else { return false }
            let top = above[boundary].dropFirst().trimmingCharacters(in: .whitespaces)
            let history = answer.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return history == [top] + answerRows.filter { !$0.isEmpty }
        }
        let unclear = "入力欄のすぐ上に、前の回答と同じ質問が見えます。今の質問か判別できません。"
        if block.contains(where: cursor) { throw PromptIssue.question }
        if let title = block.firstIndex(where: heading) {
            // A checkbox embedded in a multi-line list is not a standalone
            // legacy header. A leading rule or live cursor always wins.
            let checks = block[title].hasPrefix("☐") || block[title].hasPrefix("☑")
            let list = checks && block.count > 1 && !block.contains(where: rule)
                && block.allSatisfy { !heading($0) || $0.hasPrefix("☐") || $0.hasPrefix("☑") }
                && tail.indices.allSatisfy { original[$0].first?.isWhitespace == true || tail[$0].isEmpty }
            if !list {
                // Multiple tabs including the Submit tab belong to the
                // review itself. A transcript must not authorize a submit.
                let tabs = block[title].range(of: #"^Ask\s{2,}.+\s{2,}Submit$"#, options: .regularExpression) != nil
                guard !tabs, !block.contains(where: rule), quoted() else { throw PromptIssue.question }
                if !gap || waiting || block.count > 1 { return unclear }
            }
        }
        if let last = block.last {
            // A stand-alone control strip touching the frame (also the
            // terminal fallback with no transcript) is not prose containing
            // a shortcut name. Never search sentences for these words.
            if last.range(of: #"^(?:enter to (?:select|confirm)|esc to cancel|submit answers|not answered)(?:\s*·\s*esc to cancel)?$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil && !quoted() { throw PromptIssue.question }
            if let boundary, !gap, block.count == 1 {
                let first = above[boundary].dropFirst().trimmingCharacters(in: .whitespaces)
                if answer == first {
                    return "前の回答と入力欄の間に新しい行があり、質問が始まったか確かめられません。"
                }
                if terminalOnly {
                    return "入力欄の直前に、回答の続きか質問かを確かめられない行があります。"
                }
            }
            if waiting && !block.allSatisfy(rule) && !quoted() {
                return "PC に待機の表示が残り、質問が終わったか確かめられません。"
            }
        }
        if let boundary, block.isEmpty, !gap {
            // A redraw can leave a title above a single old output row.
            // Stop at the previous paragraph or output marker, independent
            // of screen width and of the number of rows in the answer.
            let preceding = above[..<boundary]
            let last = preceding.lastIndex { $0.isEmpty || output($0) }
            if preceding[(last.map { $0 + 1 } ?? preceding.startIndex)...].contains(where: { heading($0) || cursor($0) }) {
                return "質問の表示と回答が続いています。今の入力先を確かめてください。"
            }
        }
        return nil
    }

    // Codex uses a different caret and has no pair of rules. Only the
    // actual placeholder or a blank line can precede its status strip.
    static func codexPrompt(_ lines: [String], waiting: Bool) throws -> Frame {
        let rows = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let index = rows.lastIndex(where: { $0.hasPrefix("›") }) else { throw PromptIssue.unreadable }
        if cursor(rows[index]) { throw PromptIssue.question }
        guard rows[index] == "›" || rows[index] == "› Ask Codex to do anything" else { throw PromptIssue.draft }
        let footer = rows.dropFirst(index + 1).filter { !$0.isEmpty }
        let status = #"^Context\s+\d+%\s+(?:left|used)(?:\s+·\s+.+)?\s+·\s+(?:Ready|Working|Thinking|Starting|Waiting)$"#
        guard footer.count <= 3, footer.allSatisfy({
            $0 == "? for shortcuts" || $0.range(of: status, options: .regularExpression) != nil
        }) else { throw PromptIssue.draft }
        let above = rows[..<index]
        let start = above.lastIndex(where: { $0.hasPrefix("• ") || $0.hasPrefix("╰") }).map { $0 + 1 } ?? 0
        if above[start...].contains(where: cursor) { throw PromptIssue.question }
        let uncertain = waiting || footer.isEmpty || footer.contains { $0.hasSuffix("· Waiting") || $0.hasSuffix("· Starting") }
        return Frame(lines: lines, input: index, queueHint: false,
                     reason: uncertain ? "Codex が入力を受け付ける状態か確かめられません。" : nil)
    }

    static func prompt(_ lines: [String], emptyHistory: Bool, latest: TalkEvent? = nil,
                       terminalOnly: Bool = false, waiting: Bool = false) throws -> Frame {
        let rows = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let index = rows.lastIndex(where: { $0.hasPrefix("❯") }), index > 0, rule(rows[index - 1]),
              let bottom = rows.indices.dropFirst(index + 1).first(where: { !rows[$0].isEmpty }),
              rule(rows[bottom]) else { throw PromptIssue.unreadable }
        let value = rows[index].dropFirst().trimmingCharacters(in: .whitespaces)
        let hint = ["Press up to edit queued messages", "Press up to select a queued message",
                    "Press up to edit queued messages, Enter to send them immediately",
                    "Press up to select a queued message, then Enter to edit it"].contains(value)
        if !value.isEmpty && !hint {
            let examples = [#"Try "fix typecheck errors""#, #"Try "refactor <filepath>""#]
            guard !waiting, emptyHistory, examples.contains(value), rows.filter({ $0.hasPrefix("❯") }).count == 1,
                  TalkFreshStart.parse(lines: lines, agent: "claude")?.awaitingInput == true else { throw PromptIssue.draft }
        }
        let footer = rows.dropFirst(bottom + 1).filter { !$0.isEmpty }
        if footer.contains(where: { heading($0) || cursor($0) }) { throw PromptIssue.question }
        // A narrow status strip may truncate CTX to C…. Only accept the
        // clipped segment with its matching session and mode rows.
        let clipped = footer.count == 3 && footer[1].contains("│ sid ") && footer[2].hasPrefix("-- INSERT --")
            && footer[0].range(of: #"^(?:Opus|Sonnet|Haiku|Claude)\b[^│]*│[^│]*│\s*C…$"#,
                               options: .regularExpression) != nil
        guard footer.count <= 5, footer.dropFirst(clipped ? 1 : 0).allSatisfy(statusLine)
        else { throw PromptIssue.unreadable }
        let above = rows[..<(index - 1)]
        var reason = try adjacentPanel(above, original: lines, latest: latest, terminalOnly: terminalOnly, waiting: waiting)
        if !value.isEmpty && !hint {
            reason = "PC の入力例と同じ文が見えます。書きかけの文か判別できません。"
        } else if hint && above.contains(where: { !$0.isEmpty }) {
            reason = "送信待ちの案内と同じ文が見えます。書きかけの文か判別できません。"
        }
        return Frame(lines: lines, input: index, queueHint: hint, reason: reason)
    }
}

struct TalkAskResponse: Decodable, Sendable {
    var available: Bool?
    var fingerprint: String?
    var ask: TalkAsk?
    var picker: TalkPicker? = nil
    var dialog: TalkDialog? = nil
    var pending: TalkPendingQuestion? = nil
    /// Outside `ask`: the server says the question may be answered in free text.
    /// Absent from a server from before 2026-11-18, which reads as "not allowed".
    var freeTextAllowed: Bool? = nil
    var requestId: String? = nil
    struct Receipt: Decodable, Sendable {
        let requestId: String?
        let result: String?
    }
    var lastAnswer: Receipt? = nil
    var canAnswer: Bool? = nil
    var answerBlockedReason: String? = nil
    var deliveryState: String? = nil
    var pcRequired: Bool? = nil

    private(set) var invalidRequestID = false
    var competingOperations: Bool { ask != nil && (pending != nil || picker != nil || dialog != nil) }
    var canReturnToUnansweredItem: Bool {
        available == true && !invalidRequestID && pcRequired != true && ask == nil && picker == nil
            && answerBlockedReason == "reviewUnanswered" && canAnswer != true
            && dialog?.fingerprint?.isEmpty == false && dialog?.hasUnansweredItem == true
            && (dialog?.keys ?? []).contains(where: { $0 != "enter" && TalkDialog.allowedKeys.contains($0) })
    }

    // An identified hold can outlive every visible element of the question.
    // A terminal explanation of closure is not itself an input operation.
    var hasDeliveryHold: Bool {
        deliveryState == "unknown" && !canReturnToUnansweredItem
    }
    var permitsOrdinaryInput: Bool {
        guard available == true, !invalidRequestID || closedExplanation,
              ask == nil, picker == nil, dialog == nil, pcRequired != true,
              fingerprint == nil, freeTextAllowed != true, canAnswer != true,
              (pending == nil && !blocksAnswer) || closedExplanation else { return false }
        if deliveryState == "received" {
            return answerRequestID != nil && lastAnswer?.requestId == answerRequestID && lastAnswer?.result == "delivered"
        }
        return deliveryState == nil && requestId == nil
    }

    var blocksAnswer: Bool { canAnswer == false || answerBlockedReason?.isEmpty == false || pcRequired == true }
    var permitsCardAnswer: Bool {
        guard available == true, let ask, !invalidRequestID, !competingOperations,
              fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false, !blocksAnswer,
              ask.kind != "review" || ask.reviewComplete else { return false }
        if let id = answerRequestID {
            guard canAnswer == true, lastAnswer?.requestId != id else { return false }
        } else if requestId != nil { return false }
        // v8 explicitly reopens a not-sent operation and can advance to a
        // following tab of the same request. Neither state proves delivery.
        switch deliveryState {
        case nil: return true
        case "advanced", "next", "notSent": return canAnswer == true && answerRequestID != nil
        default: return false
        }
    }

    var hasOperation: Bool {
        picker != nil || dialog != nil || (pending?.source == "transcript" && pending?.questions?.isEmpty == false)
    }
    var closedExplanation: Bool {
        ask == nil && !hasOperation && pending?.source == "terminal" && answerBlockedReason == "questionClosed"
    }
    var answerRequestID: String? {
        guard let requestId, !requestId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return requestId
    }
}
extension TalkAskResponse {
    private enum Fields: String, CodingKey {
        case available, fingerprint, ask, picker, dialog, pending, freeTextAllowed
        case requestId, lastAnswer, canAnswer, answerBlockedReason, deliveryState, pcRequired
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Fields.self)
        // Legacy servers omit permission fields. An explicit null or a value
        // of the wrong type must never turn into a permissive legacy default.
        available = c.contains(.available) ? try c.decode(Bool.self, forKey: .available) : nil
        canAnswer = c.contains(.canAnswer) ? try c.decode(Bool.self, forKey: .canAnswer) : nil
        pcRequired = c.contains(.pcRequired) ? try c.decode(Bool.self, forKey: .pcRequired) : nil
        deliveryState = c.contains(.deliveryState) ? try c.decode(String.self, forKey: .deliveryState) : nil
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
        ask = try c.decodeIfPresent(TalkAsk.self, forKey: .ask)
        picker = try c.decodeIfPresent(TalkPicker.self, forKey: .picker)
        dialog = try c.decodeIfPresent(TalkDialog.self, forKey: .dialog)
        pending = try c.decodeIfPresent(TalkPendingQuestion.self, forKey: .pending)
        freeTextAllowed = try c.decodeIfPresent(Bool.self, forKey: .freeTextAllowed)
        requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
        invalidRequestID = c.contains(.requestId) && (answerRequestID == nil
            || requestId?.trimmingCharacters(in: .whitespacesAndNewlines) != requestId)
        lastAnswer = try c.decodeIfPresent(Receipt.self, forKey: .lastAnswer)
        answerBlockedReason = try c.decodeIfPresent(String.self, forKey: .answerBlockedReason)
        if answerBlockedReason == "reviewUnanswered" { dialog?.keys?.removeAll { $0 == "enter" } }
    }
}

struct TalkAsk: Decodable, Sendable {
    var kind: String?
    var header: String?
    var question: String?
    var multi_select: Bool?
    var tabs: [Tab]?
    var options: [Option]?
    var review_answers: [String: String]?
    var reviewComplete: Bool {
        guard let answers = review_answers, !answers.isEmpty else { return false }
        for tab in tabs ?? [] where tab.answered == false && tab.label?.lowercased() != "submit" { return false }
        return answers.values.allSatisfy {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty && value.lowercased() != "not answered"
        }
    }
    /// `submit` and `cancel` rows are the review screen's own; neither is ever offered.
    var visibleOptions: [Option] { (options ?? []).filter { $0.role != "submit" && $0.role != "cancel" } }
    static func choosable(_ option: Option) -> Bool {
        option.role == "option" && option.index.map { (1...9).contains($0) } == true
    }
    /// The one row a typed answer goes into, when the server allows typing at all.
    static func freeTextRow(_ option: Option, allowed: Bool) -> Bool {
        allowed && option.role == "typeSomething" && option.index.map { (1...9).contains($0) } == true
    }
    /// What the phone checks itself before offering a text box, on top of the
    /// server's `freeTextAllowed`: a single or tabbed question, no review, no
    /// multi-select, and exactly one typing row that holds nothing typed on the PC.
    func offersFreeText(serverAllows: Bool?) -> Bool {
        guard serverAllows == true, kind != "review", multi_select != true else { return false }
        let rows = visibleOptions.filter { $0.role == "typeSomething" && $0.index.map { (1...9).contains($0) } == true }
        return rows.count == 1 && (rows[0].draft ?? "").isEmpty
    }
    /// A row the PC has typed into: the card says so instead of offering a box.
    var hasPCDraft: Bool {
        visibleOptions.contains { $0.role == "typeSomething" && !($0.draft ?? "").isEmpty }
    }
    struct Tab: Decodable, Sendable { var label: String?; var active: Bool?; var answered: Bool? }
    struct Option: Decodable, Sendable {
        var index: Int?; var label: String?; var description: String?; var role: String?; var checked: Bool?
        /// Only on a `typeSomething` row that has text typed on the PC.
        var draft: String? = nil
    }
}
enum TalkTimeline {
    struct Row: Identifiable, Equatable, Sendable {
        var id: String; var kind: Kind; var showsHeader = true
        fileprivate var eventCount: Int {
            switch kind { case .day: 0; case .event: 1; case .tools(let events): events.count }
        }
    }
    enum Kind: Equatable, Sendable { case day(Date), event(TalkEvent), tools([TalkEvent]) }
    // app.js groupTimelineEvents:2747 / timelineBubbles:2816.
    static func rows(_ events: [TalkEvent], calendar: Calendar = .current,
                     startingWith counts: [String: Int] = [:]) -> [Row] {
        var result: [Row] = []
        var previousDay: Date?
        var toolDay: Date?, toolKey = ""
        var tools: [TalkEvent] = []
        func flushTools() {
            guard !tools.isEmpty else { return }
            result.append(Row(id: "tools:\(toolKey)", kind: .tools(tools)))
            tools = []
        }
        var previousMessage: TalkEvent?
        var occurrences = counts
        for event in events {
            let stableKey = event.stableKey
            let occurrence = occurrences[stableKey, default: 0]
            occurrences[stableKey] = occurrence + 1
            let key = "\(stableKey):\(occurrence)"
            let day = event.date.map { calendar.startOfDay(for: $0) }
            let tool = event.isToolOnly
            if !tool || day != toolDay { flushTools() }
            if let day, day != previousDay {
                result.append(Row(id: "day:\(day.timeIntervalSince1970):\(key)", kind: .day(day)))
                previousDay = day
            }
            if tool {
                if tools.isEmpty { toolKey = key; toolDay = day }
                tools.append(event)
                // A tool chip cannot supply a missing author header or continue a user's run.
                if previousMessage?.role != "assistant" { previousMessage = nil }
            } else {
                let machine = TalkMachineMessage.kind(event.text) != nil
                let showHeader = machine || !compact(event, after: previousMessage, calendar: calendar)
                result.append(Row(id: key, kind: .event(event), showsHeader: showHeader))
                previousMessage = machine ? nil : event
            }
        }
        flushTools()
        return result
    }
    private static func compact(_ event: TalkEvent, after previous: TalkEvent?, calendar: Calendar) -> Bool {
        guard let previous, previous.role == event.role, let start = previous.date, let end = event.date,
              calendar.isDate(start, inSameDayAs: end) else { return false }
        let elapsed = end.timeIntervalSince(start)
        return elapsed >= 0 && elapsed <= 300
    }
    // Each piece starts as an independent timeline. Only its first day,
    // leading tools and first message can depend on what came before it.
    private struct Layout {
        var rows: [Row]
        var firstDay: Int?, firstMessage: Int?
        var lastDay: Date?, previousMessage: TalkEvent?

        init(_ rows: [Row] = []) {
            self.rows = rows
            for (i, row) in rows.enumerated() {
                switch row.kind {
                case .day(let day):
                    if firstDay == nil { firstDay = i }
                    lastDay = day
                case .event(let event):
                    if firstMessage == nil { firstMessage = i }
                    previousMessage = event
                case .tools:
                    if previousMessage?.role != "assistant" { previousMessage = nil }
                }
            }
            if let last = previousMessage, TalkMachineMessage.kind(last.text) != nil { previousMessage = nil }
        }

        mutating func append(_ next: inout Layout, calendar: Calendar) {
            guard !next.rows.isEmpty else { return }
            guard !rows.isEmpty else { self = next; return }
            // The first dated event need not be the first event.
            if let i = next.firstDay, case .day(let day) = next.rows[i].kind, day == lastDay {
                next.rows.remove(at: i)
                if let m = next.firstMessage, m > i { next.firstMessage = m - 1 }
            }
            if let i = next.firstMessage, case .event(let event) = next.rows[i].kind {
                let followsTools = i > 1 || (i == 1 && next.rows[0].eventCount > 0)
                if (!followsTools || previousMessage?.role == "assistant"),
                   compact(event, after: previousMessage, calendar: calendar), TalkMachineMessage.kind(event.text) == nil {
                    next.rows[i].showsHeader = false
                }
                previousMessage = next.previousMessage
            } else if previousMessage?.role != "assistant" { previousMessage = nil }
            lastDay = next.lastDay ?? lastDay

            var skip = 0
            if case .tools(let left) = rows[rows.count - 1].kind, case .tools(let right) = next.rows[0].kind,
               left.last?.date.map({ calendar.startOfDay(for: $0) }) == right.first?.date.map({ calendar.startOfDay(for: $0) }) {
                rows[rows.count - 1].kind = .tools(left + right)
                skip = 1
            }
            let offset = rows.count - skip
            if firstDay == nil { firstDay = next.firstDay.map { $0 + offset } }
            if firstMessage == nil { firstMessage = next.firstMessage.map { $0 + offset } }
            rows += next.rows.dropFirst(skip)
        }

        // An unchanged suffix cut from the middle may have inherited a day
        // and a folded header. Make it independent before joining it again.
        static func suffix(_ slice: ArraySlice<Row>, calendar: Calendar) -> Self {
            var rows = Array(slice)
            for (i, row) in rows.enumerated() {
                let event: TalkEvent?, key: String
                switch row.kind {
                case .day: return Layout(rows)
                case .event(let value): event = value; key = row.id
                case .tools(let values): event = values.first; key = String(row.id.dropFirst("tools:".count))
                }
                if let date = event?.date {
                    let day = calendar.startOfDay(for: date)
                    rows.insert(Row(id: "day:\(day.timeIntervalSince1970):\(key)", kind: .day(day)), at: i)
                    break
                }
            }
            return Layout(rows)
        }
    }

    struct History {
        enum Change { case none, prepended, appended, revised }
        private(set) var events: [TalkEvent] = []
        private var layout = Layout()
        var rows: [Row] { layout.rows }
        private var calendar: Calendar
        private var minimumCursor: Int?
        private(set) var maximumCursor: Int?
        private var unpositioned: [String: Int] = [:]

        init(_ events: [TalkEvent] = [], calendar: Calendar = .current) {
            self.calendar = calendar
            let page = Self.ordered(events)
            self.events = page
            layout = Layout(TalkTimeline.rows(page, calendar: calendar))
            remember(page)
        }

        // The positioned subsequence is ordered, even in a legacy mixed page.
        // Send reconciliation only considers cursors above its watermark.
        func events(after cursor: Int) -> ArraySlice<TalkEvent> {
            if let i = events.lastIndex(where: { $0.cursor.map { $0 <= cursor } ?? false }) {
                return events[(i + 1)...]
            }
            return events[...]
        }

        private static func ordered(_ page: [TalkEvent]) -> [TalkEvent] {
            var last: Int?
            for event in page {
                guard let cursor = event.cursor else { continue }
                if let last, last >= cursor { return merge(older: [], newer: page) }
                last = cursor
            }
            return page
        }

        private mutating func remember(_ page: [TalkEvent]) {
            for event in page {
                if let cursor = event.cursor {
                    minimumCursor = min(minimumCursor ?? cursor, cursor)
                    maximumCursor = max(maximumCursor ?? cursor, cursor)
                } else { unpositioned[event.stableKey, default: 0] += 1 }
            }
        }

        // An old server may ignore after and return a sliding window. Trim
        // just the matching overlap. Corrected text still takes the edit path.
        private func trimmingOverlap(_ page: [TalkEvent], older: Bool) -> [TalkEvent] {
            guard unpositioned.isEmpty, let start = minimumCursor, let end = maximumCursor,
                  let first = page.first?.cursor, let last = page.last?.cursor, first <= end, last >= start,
                  page.allSatisfy({ $0.cursor != nil }) else { return page }
            if older {
                let overlap = page.drop { ($0.cursor ?? start) < start }
                if events.prefix(overlap.count).elementsEqual(overlap) { return Array(page.dropLast(overlap.count)) }
            } else {
                let overlap = page.prefix { ($0.cursor ?? end) <= end }
                if events.suffix(overlap.count).elementsEqual(overlap) { return Array(page.dropFirst(overlap.count)) }
            }
            return page
        }

        // Normal before/after pages touch only the page and its join. The flat
        // arrays still move on prepend, but the old bodies, dates and IDs survive.
        @discardableResult mutating func add(_ incoming: [TalkEvent], older: Bool,
                                            calendar: Calendar = .current) -> Change {
            guard !incoming.isEmpty else { return .none }
            let ordered = Self.ordered(incoming)
            let page = self.calendar == calendar ? trimmingOverlap(ordered, older: older) : ordered
            guard !page.isEmpty else { return .none }
            let separate = page.allSatisfy { event in
                guard let cursor = event.cursor else { return unpositioned[event.stableKey] == nil }
                if older { return minimumCursor.map { cursor < $0 } ?? true }
                return maximumCursor.map { cursor > $0 } ?? true
            }
            if separate && self.calendar == calendar {
                var part = Layout(TalkTimeline.rows(page, calendar: calendar))
                if older {
                    part.append(&layout, calendar: calendar)
                    layout = part
                    events.insert(contentsOf: page, at: 0)
                } else {
                    layout.append(&part, calendar: calendar)
                    events += page
                }
                remember(page)
                return older ? .prepended : .appended
            }
            let joined = older ? merge(older: page, newer: events, preferOlder: true) : merge(older: events, newer: page)
            guard self.calendar == calendar else { self = History(joined, calendar: calendar); return .revised }
            guard joined != events else { return .none }
            revise(joined)
            return .revised
        }

        // A gap in the cached window, a correction or a repeated cursorless
        // key can edit the interior. Retain intact runs on both sides. A cut
        // inside a tool group includes that entire group in the edit.
        private mutating func revise(_ joined: [TalkEvent]) {
            var counts: [String: Int] = [:]
            for event in joined where event.cursor == nil { counts[event.stableKey, default: 0] += 1 }
            var prefix = 0, suffix = 0
            let limit = min(events.count, joined.count)
            while prefix < limit && events[prefix] == joined[prefix] { prefix += 1 }
            while suffix < limit - prefix {
                let old = events[events.count - 1 - suffix]
                guard old == joined[joined.count - 1 - suffix] else { break }
                if old.cursor == nil && counts[old.stableKey] != unpositioned[old.stableKey] { break }
                suffix += 1
            }
            var lower = 0, upper = layout.rows.count, left = 0, right = 0
            while left < prefix {
                let n = layout.rows[lower].eventCount
                if left + n > prefix { break }
                left += n; lower += 1
            }
            if lower > 0, case .day = layout.rows[lower - 1].kind { lower -= 1 }
            while right < suffix {
                let n = layout.rows[upper - 1].eventCount
                if right + n > suffix { break }
                right += n; upper -= 1
            }
            var result = Layout(Array(layout.rows[..<lower]))
            var occurrences: [String: Int] = [:]
            for event in joined.prefix(left) where event.cursor == nil { occurrences[event.stableKey, default: 0] += 1 }
            var edit = Layout(TalkTimeline.rows(Array(joined[left..<(joined.count - right)]), calendar: calendar,
                                                startingWith: occurrences))
            result.append(&edit, calendar: calendar)
            var suffixLayout = Layout.suffix(layout.rows[upper...], calendar: calendar)
            if let i = suffixLayout.firstMessage { suffixLayout.rows[i].showsHeader = true }
            result.append(&suffixLayout, calendar: calendar)
            layout = result
            events = joined
            unpositioned = counts
            minimumCursor = joined.lazy.compactMap(\.cursor).first
            maximumCursor = joined.reversed().lazy.compactMap(\.cursor).first
        }
    }

    static func maxCursor(_ events: [TalkEvent]) -> Int { events.lazy.compactMap(\.cursor).max() ?? 0 }
    static func merge(older: [TalkEvent], newer: [TalkEvent]) -> [TalkEvent] {
        merge(older: older, newer: newer, preferOlder: false)
    }
    private static func merge(older: [TalkEvent], newer: [TalkEvent], preferOlder: Bool) -> [TalkEvent] {
        // A cached window can extend on either side of an incoming page. The
        // cursor orders the union, even if neither input is a prefix of it.
        var positioned: [Int: TalkEvent] = [:]
        var legacy: [(event: TalkEvent, left: Int?, right: Int?, older: Bool)] = []
        var positions: [String: [Int]] = [:], seen: [String: Int] = [:]
        func collect(_ page: [TalkEvent], first: Bool) {
            var left: Int?, right: Int?
            for (i, event) in page.enumerated() {
                if let cursor = event.cursor {
                    // The response wins even when a before read overlaps a stale cache.
                    if first || !preferOlder || positioned[cursor] == nil { positioned[cursor] = event }
                    left = cursor
                    continue
                }
                // Look ahead once per cursorless run. Match the nth occurrence
                // only to the nth in the other page. A sparse copy can lack one
                // or both neighbors that bound the same entry in a fuller page.
                if i == 0 || page[i - 1].cursor != nil { right = page[i...].lazy.compactMap(\.cursor).first }
                let key = event.stableKey
                if first { positions[key, default: []].append(legacy.count) }
                else {
                    let n = seen[key, default: 0]
                    seen[key] = n + 1
                    if let indexes = positions[key], n < indexes.count {
                        let index = indexes[n], saved = legacy[index]
                        let lower = [saved.left, left].compactMap { $0 }.max()
                        let upper = [saved.right, right].compactMap { $0 }.min()
                        // Disjoint bounds cannot describe a single position.
                        // Keep the original occurrence in that ambiguous case.
                        if let lower, let upper, lower >= upper { continue }
                        legacy[index].left = lower
                        legacy[index].right = upper
                        continue
                    }
                }
                legacy.append((event, left, right, first))
            }
        }
        collect(older, first: true)
        collect(newer, first: false)
        var before: [Int: [TalkEvent]] = [:], after: [Int: [TalkEvent]] = [:]
        var leading: [TalkEvent] = [], trailing: [TalkEvent] = []
        for item in legacy {
            if let cursor = item.left { after[cursor, default: []].append(item.event) }
            else if let cursor = item.right { before[cursor, default: []].append(item.event) }
            else if item.older { leading.append(item.event) }
            else { trailing.append(item.event) }
        }
        var result = leading
        result.reserveCapacity(older.count + newer.count)
        for cursor in positioned.keys.sorted() {
            if let run = before[cursor] { result += run }
            if let event = positioned[cursor] { result.append(event) }
            if let run = after[cursor] { result += run }
        }
        result += trailing
        return result
    }
}
enum TalkMachineMessage {
    // app.js machineMessageKind:5412. Preserve literal content inside disclosures.
    static func kind(_ text: String) -> String? {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.hasPrefix("This session is being continued from a previous conversation that ran out of") { return "context-summary" }
        // Every remaining form starts with a tag. Plain messages never need a regex.
        guard source.utf8.first == 0x3c else { return nil }
        let known = ["task-notification", "system-reminder", "command-name", "command-message", "local-command-stdout", "user-prompt-submit-hook"]
        for name in known {
            if source.range(of: "^<\(name)(?=[\\s>])", options: .regularExpression) != nil {
                let end = source.range(of: "</\(name)>")
                if end == nil || end?.upperBound == source.endIndex { return name }
            }
        }
        guard let regex = try? NSRegularExpression(pattern: #"<\/?([A-Za-z_][\w:.-]*)(?:\s+[^<>]*?)?\s*\/?>"#) else { return nil }
        let ns = source as NSString
        var stack: [String] = [], first: String?, end = 0
        for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            if stack.isEmpty && !ns.substring(with: NSRange(location: end, length: match.range.location - end)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            let token = ns.substring(with: match.range), name = ns.substring(with: match.range(at: 1))
            if first == nil { first = name }
            if token.hasPrefix("</") { if stack.popLast() != name { return nil } }
            else if !token.hasSuffix("/>") { stack.append(name) }
            end = NSMaxRange(match.range)
        }
        return stack.isEmpty && ns.substring(from: end).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? first : nil
    }
}
