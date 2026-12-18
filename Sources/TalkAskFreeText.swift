import Foundation

/// What a question card sends: numbered choices, or one typed answer.
/// An array literal still means the choices, so `[1]` keeps its old meaning.
enum TalkAskAnswer: Sendable, Equatable, ExpressibleByArrayLiteral {
    case choices(Set<Int>)
    case text(String)
    init(arrayLiteral elements: Int...) { self = .choices(Set(elements)) }
}

/// The typed answer as the server will accept it: any run of spaces and line
/// breaks becomes one space, the ends are trimmed, and it holds 1 to 1000
/// characters with no control characters.
enum TalkAskFreeText {
    static let limit = 1000
    enum Check: Equatable, Sendable {
        case empty, tooLong(Int), badCharacter
        /// Only the name of one of the card's own rows ("Cancel."): the server refuses it.
        case reserved
        case ok(String)
        var text: String? { if case .ok(let value) = self { value } else { nil } }
        /// The line shown under the box when the answer cannot be sent.
        var reason: String? {
            switch self {
            case .tooLong(let count): TalkAskFreeCopy.tooLong(count)
            case .badCharacter: TalkAskFreeCopy.badCharacter
            case .reserved: TalkAskFreeCopy.reserved
            case .empty, .ok: nil
            }
        }
    }
    /// The spaces the server folds (Python's regex whitespace). Not
    /// CharacterSet.whitespacesAndNewlines: that also takes U+200B, which the
    /// server counts as a character it refuses.
    private static let spaces: CharacterSet = {
        var set = CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}\u{1C}\u{1D}\u{1E}\u{1F}\u{85}\u{A0}\u{1680}")
        set.insert(charactersIn: Unicode.Scalar(0x2000)!...Unicode.Scalar(0x200A)!)
        set.insert(charactersIn: "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")
        return set
    }()
    static func normalize(_ value: String) -> String {
        value.components(separatedBy: spaces).filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func check(_ value: String) -> Check {
        let text = normalize(value)
        if text.isEmpty { return .empty }
        for scalar in text.unicodeScalars where scalar.value != 0x200D {
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: return .badCharacter
            default: break
            }
        }
        let count = text.unicodeScalars.count
        if count > limit { return .tooLong(count) }
        return isReserved(text) ? .reserved : .ok(text)
    }
    /// The server's own test (`ASK_RESERVED_ANSWERS`): drop trailing dots, trim, lower-case,
    /// and compare with the names of the card's rows. A sentence that merely contains one passes.
    private static let reservedNames: Set<String> = ["type something", "submit", "submit answers", "cancel", "chat about this"]
    static func isReserved(_ text: String) -> Bool {
        var value = Substring(text)
        while value.hasSuffix(".") { value = value.dropLast() }
        return reservedNames.contains(String(value).trimmingCharacters(in: spaces).lowercased())
    }
}

enum TalkAskFreeCopy {
    static let rowTitle = "自分で書いて答える"
    static let placeholder = "ここに書く"
    static let newlineNote = "改行は空白になります"
    static let chatOnPC = "Chat about this は PC で"
    static let typeOnPC = "自由入力は PC で"
    static let pcDraft = "PCの自由入力の欄に書きかけがあります"
    static let reserved = "選択肢の名前と同じ言葉だけでは送れません"
    static let badCharacter = "使えない文字が入っています。取り除いてください"
    static func tooLong(_ count: Int) -> String { "\(TalkAskFreeText.limit) 字までです。いま \(count) 字です" }
    static let left = "閉じる前に、PC の自由入力欄に残った文字を確かめてください。"
    static let tooLongForPC = "PCの画面に収まらない長さです。短くするか、PCで答えてください"
    static let vimNormal = "PCの入力欄が vim のノーマルモードです。PCで答えてください (この問いはスマホからは送れません)"
    static let invalidForPC = "使えない文字が入っています (見えない文字や一部の絵文字)。消してから送ってください"
    /// Refusals the server makes after the number key and before any text: nothing was typed
    /// on the PC, the typed text is still in the card, and it can be sent again at once.
    /// (After `vim` the PC cursor stays on the typing row, so the phone cannot answer that question.)
    static func refusal(_ code: String) -> String? {
        switch code {
        case "askFreeTextTooLong": tooLongForPC
        case "askFreeTextVim": vimNormal
        case "askFreeTextInvalid": invalidForPC
        default: nil
        }
    }
    static var refusals: [String] { [tooLongForPC, vimNormal, invalidForPC] }
}

/// Each request is addressed at creation, then validated again after the keyboard
/// or the field has settled. The field reports focus and growth to its
/// hosting room, which supplies the question the card was built for.
enum TalkAskReveal {
    static let notification = Notification.Name("TalkAskReveal")
    static let id = "talk.ask.confirm"
    @MainActor static func request(after delay: Duration, in room: TalkStore, question: String) {
        guard focused(in: room, question: question) else { return }
        let revision = room.questionRevision
        let asked = ContinuousClock.now
        Task { @MainActor [weak room] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let room, revision == room.questionRevision, focused(in: room, question: question) else { return }
            NotificationCenter.default.post(name: notification, object: room,
                                            userInfo: ["askedAt": asked, "question": question])
        }
    }
    @MainActor private static func focused(in room: TalkStore, question: String) -> Bool {
        guard room.question?.fingerprint == question, room.question?.freeTextAllowed == true,
              let ask = room.question?.ask, let entry = room.askFreeEntry(for: ask) else { return false }
        return entry.chosen && entry.focused
    }
    static func askedAt(_ value: Notification) -> ContinuousClock.Instant? {
        value.userInfo?["askedAt"] as? ContinuousClock.Instant
    }
}

/// What was typed into the open card, kept by the store so a card the 3 and
/// 6 second rereads rebuild does not lose it. `key` is the question it belongs to.
struct TalkAskFreeEntry: Equatable, Sendable {
    var key: String
    var text = ""
    var chosen = false
    /// The box had the keyboard: only then does a rebuilt card take it back.
    var focused = false
}
