import Foundation

enum SeatCloseBusyState: Equatable, Sendable {
    case working, waiting, unknown

    init(serverState: String?) {
        switch serverState {
        case "working": self = .working
        case "waiting": self = .waiting
        default: self = .unknown
        }
    }

    static func known(_ seat: ConversationSeat) -> Self? {
        if seat.working { return .working }
        if seat.needsAttention { return .waiting }
        return seat.state == .unobserved ? .unknown : nil
    }

    var message: String {
        switch self {
        case .working: "作業中です。閉じると作業が止まり、PC の mycmux のタブも閉じます。"
        case .waiting: "返事を待っています。閉じると PC の mycmux のタブも閉じます。"
        case .unknown: "いまの様子が分かりません。閉じると PC の mycmux のタブも閉じます。"
        }
    }
}

struct SeatCloseTarget: Equatable, Sendable {
    let tabID: String
    let terminalSessionID: String
    let name: String

    static func isTerminal(_ seat: ConversationSeat) -> Bool {
        let fileKinds = ["web", "browser", "file", "document"]
        return seat.role != .file && !fileKinds.contains(seat.tab.kind ?? "") && !fileKinds.contains(seat.tab.type ?? "")
    }

    init?(_ seat: ConversationSeat) {
        guard Self.isTerminal(seat),
              let tabID = seat.tab.tabId, !tabID.isEmpty,
              let sessionID = seat.tab.terminalSessionId, !sessionID.isEmpty else { return nil }
        self.tabID = tabID
        terminalSessionID = sessionID
        name = seat.name
    }

    func body(confirmBusy: Bool) throws -> Data {
        let object: [String: Any] = ["tabId": tabID, "terminalSessionId": terminalSessionID, "confirmBusy": confirmBusy]
        return try JSONSerialization.data(withJSONObject: object)
    }
}

struct SeatCloseResponse: Decodable, Sendable {
    var closed: Bool?
    var tabId: String?
    var terminalSessionId: String?
    var paneId: String?
    var workspaceId: String?
    var paneRemoved: Bool?
    var state: String?
    var error: String?
}

enum SeatCloseResult: Equatable, Sendable {
    case closed, alreadyClosed, closing
    case busy(SeatCloseBusyState)
    case lastTabRefused, changed, unverified, unavailable

    static func classify(status: Int, data: Data) -> Self {
        let body = try? JSONDecoder().decode(SeatCloseResponse.self, from: data)
        switch (status, body?.error) {
        case (200, nil): return body?.closed == true ? .closed : .unverified
        case (404, "tabNotFound"): return .alreadyClosed
        case (409, "tabClosing"): return .closing
        case (409, "tabBusy"): return .busy(.init(serverState: body?.state))
        case (409, "lastTabRefused"): return .lastTabRefused
        case (409, "tabChanged"), (409, "tabNotClosable"), (409, "tabNeedsConfirmation"): return .changed
        case (502, "tabNotClosed"), (502, "closeUnverified"): return .unverified
        default: return .unavailable
        }
    }

    var keepsHidden: Bool {
        switch self {
        case .closed, .alreadyClosed, .closing: true
        default: false
        }
    }

    func notice(name: String) -> String? {
        switch self {
        case .closed: "「\(name)」を閉じました"
        case .alreadyClosed: "「\(name)」はもう閉じていました"
        case .closing: "「\(name)」はいま閉じているところです"
        case .lastTabRefused: "ワークスペースの最後のタブなので閉じられません。PC で閉じてください"
        case .changed: "PC でタブが変わったため閉じませんでした"
        case .unverified: "閉じたか確かめられませんでした。一覧を確かめてください"
        case .unavailable: "PC につながらず閉じられませんでした"
        case .busy: nil
        }
    }
}

enum SeatCloseSource: Hashable, Sendable {
    case activity, search, background, drawer, talk(String), launchTalk(UUID)

    var talkDestination: Destination? {
        switch self {
        case .talk(let id): .talk(id)
        case .launchTalk(let id): .launchTalk(id)
        default: nil
        }
    }

    static func destination(_ destination: Destination?) -> Self {
        switch destination {
        case .search: .search
        case .background: .background
        case .talk(let id): .talk(id)
        case .launchTalk(let id): .launchTalk(id)
        default: .activity
        }
    }
}

struct SeatCloseConfirmation: Identifiable, Sendable {
    let id = UUID()
    let target: SeatCloseTarget
    let busy: SeatCloseBusyState
    let source: SeatCloseSource
    let base: String
    let revision: Int
    let createdAt: Date
    var title: String { "「\(target.name)」を閉じますか？" }
}

struct SeatCloseNotice: Identifiable, Sendable {
    let id = UUID()
    let message: String
    let source: SeatCloseSource
    let createdAt: Date
}

struct PendingSeatClose {
    let token: UUID
    var awaitingOverview = false
}
