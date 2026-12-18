import Foundation

struct TalkPicker: Decodable, Sendable, Equatable {
    var kind: String?
    var agent: String?
    var title: String?
    var notes: [String]?
    var rows: [Row]?
    var more: More?
    var adjust: Adjust?
    var body: [String]?
    var actions: [Action]?
    var keys: [String]?
    var fingerprint: String?
    struct Row: Decodable, Sendable, Equatable {
        var number: Int?
        var text: String?
        var cursor: Bool?
        var checked: Bool?
    }
    struct More: Decodable, Sendable, Equatable {
        var above: Bool?
        var below: Bool?
        var text: String?
    }
    struct Adjust: Decodable, Sendable, Equatable {
        var text: String?
        var keys: [String]?
    }
    struct Action: Decodable, Sendable, Equatable {
        var key: String?
        var text: String?
        var label: String?
        var persists: Bool?
        var title: String { TalkSelectCopy.action(label ?? text ?? "", key: key ?? "") }
        var note: String? { persists == true ? TalkSelectCopy.changesDefault : nil }
        var prominent: Bool { persists != true && label == TalkSelectCopy.sessionOnly }
        var voice: String { TalkSelectCopy.voice(label ?? text ?? "", key: key ?? "", persists: persists == true) }
    }
    var visibleRows: [Row] { (rows ?? []).filter { ($0.number ?? 0) > 0 } }
    func offers(_ key: String) -> Bool {
        !key.isEmpty && !key.contains(where: \.isNumber) && (keys ?? []).contains(key)
    }
}

struct TalkPickerReply: Decodable, Sendable {
    var sent: Bool?
    var moved: Bool?
    var key: String?
    var picker: TalkPicker?
    var dialog: TalkDialog? = nil
}

enum TalkPickerOperation: Sendable {
    case key(String, TalkPicker)
    case row(Int, TalkPicker)
    case dialogKey(String, TalkDialog)
    case interrupt
    var suffix: String { if case .row = self { return "picker/select" }; return "key" }
    var fingerprint: String? {
        switch self {
        case .key(_, let picker), .row(_, let picker): picker.fingerprint
        case .dialogKey(_, let dialog): dialog.fingerprint
        case .interrupt: nil
        }
    }
    func body() throws -> Data {
        switch self {
        case .interrupt:
            return try JSONSerialization.data(withJSONObject: ["key": "esc"], options: .sortedKeys)
        case .key(let key, let picker):
            guard picker.offers(key), let fingerprint = picker.fingerprint, !fingerprint.isEmpty else { throw TalkWriteError.forbidden }
            return try JSONSerialization.data(withJSONObject: ["key": key, "fingerprint": fingerprint], options: .sortedKeys)
        case .dialogKey(let key, let dialog):
            guard dialog.offers(key) else { throw TalkWriteError.forbidden }
            let fingerprint = dialog.fingerprint.flatMap { $0.isEmpty ? nil : $0 }
            guard key != "enter" || fingerprint != nil else { throw TalkWriteError.forbidden }
            var body = ["key": key]
            if let fingerprint { body["fingerprint"] = fingerprint }
            return try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        case .row(let number, let picker):
            guard picker.visibleRows.contains(where: { $0.number == number }),
                  let fingerprint = picker.fingerprint, !fingerprint.isEmpty else { throw TalkWriteError.forbidden }
            return try JSONSerialization.data(withJSONObject: ["number": number, "fingerprint": fingerprint], options: .sortedKeys)
        }
    }
}

extension TalkMutationClient {
    func performPicker(_ operation: TalkPickerOperation, agyIdentity: TalkAgyIdentity? = nil,
                       terminalTarget: TalkTerminalTarget? = nil, deadline: TalkReadDeadline? = nil, beforePost: (@MainActor @Sendable () -> Bool)? = nil) async throws -> TalkPickerReply {
        guard Destination.validID(sessionID), agyIdentity == nil || operation.suffix == "key" else { throw TalkWriteError.forbidden }
        // Preserve the dialog fingerprint checks on /talk. Only a raw
        // terminal stop belongs on /term for a pinned Codex session.
        var route = "talk"
        if case .interrupt = operation, terminalTarget != nil { route = "term" }
        var request = try TalkReadClient(base: base).request("\(route)/\(sessionID)/\(operation.suffix)")
        let body = try operation.body()
        request.httpMethod = "POST"
        if let terminalTarget {
            guard agyIdentity == nil else { throw TalkWriteError.forbidden }
            request.httpBody = try terminalTarget.adding(to: body, session: sessionID)
        } else { request.httpBody = try agyIdentity?.addingExpectedFields(to: body) ?? body }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(try PocketCSRF.origin(base), forHTTPHeaderField: "Origin")
        if dryRun {
            request.setValue("YES", forHTTPHeaderField: "X-Pocket-Native-Dry")
            request.setValue("native-dry-only", forHTTPHeaderField: "X-Pocket-CSRF")
        } else {
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session, deadline: deadline), forHTTPHeaderField: "X-Pocket-CSRF")
        }
        if let beforePost {
            try Task.checkCancellation()
            guard await beforePost() else { throw TalkWriteError.response(409, "askBusy") }
        }
        var (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared)
        if !dryRun, (response as? HTTPURLResponse)?.statusCode == 403,
           (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "csrfDenied" {
            await PocketCSRF.shared.forget(base: base)
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session, deadline: deadline), forHTTPHeaderField: "X-Pocket-CSRF")
            if let beforePost {
                try Task.checkCancellation()
                guard await beforePost() else { throw TalkWriteError.response(409, "askBusy") }
            }
            (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared)
        }
        guard let response = response as? HTTPURLResponse else { throw TalkWriteError.uncertain }
        guard (200..<300).contains(response.statusCode) else {
            let name = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw TalkWriteError.response(response.statusCode, name ?? "HTTP \(response.statusCode)")
        }
        return try JSONDecoder().decode(TalkPickerReply.self, from: data)
    }
}

struct TalkClearConfirmation {
    private(set) var draft: String?
    private(set) var deadline: Date?
    func armed(for text: String, now: Date = .now) -> Bool { draft == text && deadline.map { now < $0 } == true }
    mutating func reset() { draft = nil; deadline = nil }
    mutating func permits(_ text: String, now: Date = .now, agent: String? = nil) -> Bool {
        let command = TalkSlashCatalog.command(in: text)
        guard command == "/clear" || (agent == "agy" && ["/clear", "/new"].contains(command?.lowercased() ?? ""))
        else { reset(); return true }
        if armed(for: text, now: now) { reset(); return true }
        draft = text; deadline = now.addingTimeInterval(3)
        return false
    }
}

struct TalkDialog: Decodable, Sendable, Equatable {
    var kind: String?
    var agent: String?
    var lines: [String]?
    var keys: [String]?
    var fingerprint: String?
    static let allowedKeys = ["up", "down", "left", "right", "enter", "esc", "tab"]
    var hasUnansweredItem: Bool {
        (lines ?? []).contains { line in
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return text == "not answered" || text.hasSuffix(" not answered") || text.hasSuffix(":not answered")
        }
    }
    func offers(_ key: String) -> Bool {
        Self.allowedKeys.contains(key) && (keys ?? []).contains(key) && (key != "enter" || !hasUnansweredItem)
    }
}

struct TalkPendingQuestion: Decodable, Sendable, Equatable {
    var source: String?
    var questions: [Question]?
    struct Question: Decodable, Sendable, Equatable {
        var header: String?
        var question: String?
        var multiSelect: Bool?
        var options: [Option]?
    }
    struct Option: Decodable, Sendable, Equatable {
        var label: String?
        var description: String?
    }
}

struct TalkDialogConfirmation {
    private(set) var fingerprint: String?
    private(set) var deadline: Date?
    func armed(for value: String, now: Date = .now) -> Bool {
        !value.isEmpty && fingerprint == value && deadline.map { now < $0 } == true
    }
    mutating func reset() { fingerprint = nil; deadline = nil }
    mutating func permits(_ value: String, now: Date = .now) -> Bool {
        guard !value.isEmpty else { reset(); return false }
        if armed(for: value, now: now) { reset(); return true }
        fingerprint = value; deadline = now.addingTimeInterval(3)
        return false
    }
}
