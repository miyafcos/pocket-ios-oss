import SwiftUI
import os
import Observation

// What the reader did to a message stays put when it scrolls off screen, the way
// CC Pocket keeps tool expansion in PageStorage (assistant_bubble.dart) instead
// of losing it with the widget.
@MainActor @Observable final class TalkViewMemory {
    @ObservationIgnored var reviewFrames: [Int: CGRect] = [:]
    @ObservationIgnored var sections = TalkRowSections()
    // Snapshot the last visible rows before a join can shift them out of the
    // old viewport. This is a rendering hint, never a placement decision.
    @ObservationIgnored var visibleRows: [String] = []
    // A jump already reports its own row. Only its extra viewport on
    // either side can change the list independently of the frame request.
    @ObservationIgnored private var mark: String?
    private(set) var markNeighbors: Set<String> = []
    func keepNeighbors(of target: String?) {
        mark = target
        var next = sections.kept(visible: [], target: target)
        if let target, let own = sections.owners[target] { next.remove(own) }
        if next != markNeighbors { markNeighbors = next }
    }

    // One record per message, so a message's view depends on its own choices only.
    // With one shared set, folding a single reply redrew every row of the room, and
    // a room longer than the render cache parsed every message again (2026-12-12).
    @ObservationIgnored private var choices: [String: TalkMessageChoice] = [:]
    private(set) var generation = 0
    var count: Int { choices.count }

    static func key(for event: TalkEvent, rowID: String?) -> String? {
        event.cursor == nil ? rowID : event.stableKey
    }

    /// Called after the store commits the new history and its conversation.
    /// A normal prepend or append keeps every existing row, so skip the scan.
    func update(conversation: Int, rows: [TalkTimeline.Row], change: TalkTimeline.History.Change) {
        if change != .none || generation != conversation {
            sections.update(rows, change: change)
            if let mark { keepNeighbors(of: generation == conversation ? mark : nil) }
        }
        if generation != conversation {
            choices.removeAll()
            reviewFrames.removeAll()
            visibleRows = []
            generation = conversation
        } else if change == .revised, !choices.isEmpty {
            let live = Set(rows.lazy.compactMap { row -> String? in
                guard case .event(let event) = row.kind else { return nil }
                return Self.key(for: event, rowID: row.id)
            })
            choices = choices.filter { live.contains($0.key) }
        }
    }
    /// Made on first read, so the view that reads it is subscribed before the
    /// reader first changes it.
    func choice(_ key: String) -> TalkMessageChoice {
        let current = generation
        if let choice = choices[key] { return choice }
        let choice = TalkMessageChoice(generation: current)
        choices[key] = choice
        return choice
    }
    func toggleCollapsed(_ key: String) { choice(key).toggleCollapsed() }
    func togglePlain(_ key: String) { choice(key).togglePlain() }
}
@MainActor @Observable final class TalkMessageChoice {
    let generation: Int
    init(generation: Int) { self.generation = generation }
    fileprivate(set) var collapsed = false
    fileprivate(set) var plain = false
    func toggleCollapsed() { collapsed.toggle() }
    func togglePlain() { plain.toggle() }
}

struct TalkToolGroup: View {
    let motion: MotionSettings
    let events: [TalkEvent]
    let evidenceTarget: Bool
    @State private var expanded: Bool
    init(events: [TalkEvent], motion: MotionSettings, evidenceTarget: Bool = false) {
        self.motion = motion
        self.events = events; self.evidenceTarget = evidenceTarget
        _expanded = State(initialValue: TalkLaunch.evidenceFlag("-PocketEvidenceTools"))
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    Text("ツール実行 ×\(events.reduce(0) { $0 + $1.toolCount })")
                }.padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                    .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("talk.tools.toggle")
                .accessibilityValue(expanded ? "展開中" : "折りたたみ")
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(events.enumerated()), id: \.offset) { i, event in
                        HStack {
                            Text("\(i + 1).")
                            if let date = event.date { Text(date.formatted(date: .omitted, time: .standard)) }
                            Text("ツール実行 ×\(event.toolCount)")
                        }
                    }
                }.padding(.leading, 20).accessibilityIdentifier("talk.tools.details")
            }
        }.font(.footnote).foregroundStyle(.secondary).padding(.vertical, 4)
            .onReceive(NotificationCenter.default.publisher(for: TalkEvidence.notification)) { value in
                guard evidenceTarget && TalkLaunch.dryRun, let action = value.object as? String else { return }
                if action == "fold" { toggle() }
                else if action == "foldCycle" {
                    toggle()
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        toggle()
                    }
                }
            }
    }
    private func toggle() {
        withAnimation(motion.talkToolAnimation) { expanded.toggle() }
        Logger(subsystem: "dev.miyazaki.pocket", category: "TalkNative")
            .info("native_tool_toggle expanded=\(expanded)")
    }
}
/// Derived from the source only. Expansion, selection and the original text for
/// the context menu stay with the live row.
struct TalkMessageText {
    let machine: String?
    let content: TalkImageContent
    var menuText: String? { !content.paths.isEmpty && content.text.isEmpty ? nil : content.text }
    let collapsed: String?
    var long: Bool { collapsed != nil }
    func displayed(expanded: Bool) -> String { expanded ? content.text : collapsed ?? content.text }

    init(_ text: String, images: Bool) {
        machine = TalkMachineMessage.kind(text)
        content = images ? TalkImageContent.split(text) : .init(text: text, paths: [])
        let body = content.text
        let lines = body.components(separatedBy: "\n")
        collapsed = lines.count > 10 || body.count > 560
            ? String(lines.prefix(10).joined(separator: "\n").prefix(560)) + "…" : nil
    }
}

struct TalkEventView: View {
    let event: TalkEvent
    let agent: String
    let showsHeader: Bool
    var memory = TalkViewMemory()
    var imageBase: String? = nil
    @ScaledMetric(relativeTo: .subheadline) private var markSize = PocketType.talkMark
    var rowID: String? = nil
    // A local bubble can have neither a timeline ID nor a cursor. In that case
    // SwiftUI's row identity owns its choice. Never share a key made of text alone.
    @State private var localChoice: TalkMessageChoice?
    @State private var showsOriginal = false
    private var key: String? { TalkViewMemory.key(for: event, rowID: rowID) }
    var choice: TalkMessageChoice {
        if let key { return memory.choice(key) }
        if let localChoice, localChoice.generation == memory.generation { return localChoice }
        return TalkMessageChoice(generation: memory.generation)
    }
    private func select(_ selected: TalkMessageChoice, change: (TalkMessageChoice) -> Void) {
        guard selected.generation == memory.generation else { return }
        change(selected)
        if key == nil { localChoice = selected }
    }
    private var expanded: Bool { !choice.collapsed }
    // Our own markdown is hand-written, so a reply it mangles needs a way out.
    private var plain: Bool { choice.plain }
    private var author: String { event.role == "user" ? "あなた" : agent }
    var body: some View {
        if TalkScrollStubFixture.reviewPages, let cursor = event.cursor, (1...100).contains(cursor) {
            message.background {
                Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("talk.content")) }
                    action: { memory.reviewFrames[cursor] = $0 }
            }
        } else { message }
    }
    @ViewBuilder private var message: some View {
        let parsed = TalkRenderCache.shared.message(event.text, images: event.role == "user" && imageBase != nil)
        let displayed = parsed.displayed(expanded: expanded)
        if let kind = parsed.machine {
            DisclosureGroup {
                Text(event.text).font(PocketType.text).textSelection(.enabled)
                if let date = event.date { Text(date.formatted(date: .omitted, time: .shortened)).font(.footnote) }
                toolCount
            } label: { Text("システムメッセージ: \(machineLabel(kind))").font(.footnote) }
                .foregroundStyle(.secondary)
        } else if event.role == "user" {
            spoken(parsed, displayed: displayed)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if showsHeader { header }
                if event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("まだ発言がありません").font(PocketType.text).foregroundStyle(.secondary)
                } else {
                    if plain {
                        Text(displayed).font(PocketType.text).lineSpacing(PocketType.lineSpacing)
                            .textSelection(.enabled).accessibilityIdentifier("talk.plain")
                    } else {
                        TalkMarkdownView(text: displayed)
                    }
                    expansion(parsed.long)
                }
                toolCount
            }.frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { actions(parsed) }
                .accessibilityIdentifier("talk.event.\(event.role)")
        }
    }
    // The person's own words: right-hand side, in a bubble, with no mark and no
    // name. The agent keeps the left and stays flat, so the two sides read apart
    // without anyone having to check who wrote which line.
    private func spoken(_ parsed: TalkMessageText, displayed: String) -> some View {
        let imageContent = parsed.content
        return VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 0) {
                Spacer(minLength: PocketLayout.bubbleGutter)
                VStack(alignment: .trailing, spacing: 6) {
                    if let imageBase, !imageContent.paths.isEmpty {
                        TalkSentImages(paths: imageContent.paths, base: imageBase)
                            .alert("画像のパスを含む原文", isPresented: $showsOriginal) {
                                Button("原文をコピー") { copy(event.text) }
                                Button("閉じる", role: .cancel) {}
                            } message: { Text(verbatim: event.text) }
                    }
                    if !displayed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TalkLinkedText(text: displayed, markdown: false) { Text($0) }.font(PocketType.text)
                            .lineSpacing(PocketType.lineSpacing).textSelection(.enabled)
                            .padding(.horizontal, PocketLayout.bubblePaddingX)
                            .padding(.vertical, PocketLayout.bubblePaddingY)
                            .background(Color("Accent").opacity(0.16),
                                        in: RoundedRectangle(cornerRadius: PocketLayout.bubbleRadius))
                    } else if imageContent.paths.isEmpty {
                        Text("まだ発言がありません").font(PocketType.text).foregroundStyle(.secondary)
                    }
                }
            }
            expansion(parsed.long)
            if let date = event.date {
                Text(date.formatted(date: .omitted, time: .shortened))
                    .font(PocketType.small).foregroundStyle(.secondary)
            }
            toolCount
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contextMenu { actions(parsed) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("talk.event.user")
    }
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Group {
                if event.role == "user" { Image(systemName: "person.fill").font(.subheadline) }
                else {
                    AppIdentityMark(mark: AppIdentity.mark(agent), size: markSize)
                }
            }
            .foregroundStyle(event.role == "user" ? .primary
                             : AgentLook.tint(AppIdentity.mark(agent)))
            .frame(width: markSize, height: markSize)
            .background(event.role == "user" ? Color.primary.opacity(0.08)
                        : AgentLook.plate(AppIdentity.mark(agent)),
                        in: RoundedRectangle(cornerRadius: PocketLayout.markRadius))
            .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(author).font(PocketType.name)
                if let date = event.date {
                    Text(date.formatted(date: .omitted, time: .shortened)).font(PocketType.small).foregroundStyle(.secondary)
                }
            }
        }.accessibilityElement(children: .combine).accessibilityIdentifier("talk.message.header")
    }
    @ViewBuilder private func expansion(_ long: Bool) -> some View {
        if long {
            let selected = choice
            Button(selected.collapsed ? "さらに表示" : "折りたたむ") {
                select(selected) { $0.toggleCollapsed() }
            }
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    // Selecting 2000 characters of Japanese with a finger is not a way to copy a
    // reply; CC Pocket puts copy and share on the message itself.
    /// What the menu's コピー puts on the pasteboard: the current message's exact bytes,
    /// without hidden upload paths (review T14). Tests read it through a named pasteboard.
    func copy(to pasteboard: UIPasteboard) {
        pasteboard.string = TalkRenderCache.shared.message(event.text, images: event.role == "user" && imageBase != nil).menuText
    }
    @ViewBuilder private func actions(_ parsed: TalkMessageText) -> some View {
        if let text = parsed.menuText {
            Button("コピー", systemImage: "doc.on.doc") { copy(text) }
            ShareLink(item: text) { Label("共有", systemImage: "square.and.arrow.up") }
        }
        if !parsed.content.paths.isEmpty {
            Button("原文を確認（画像のパスを含む）", systemImage: "doc.text") { showsOriginal = true }
        }
        if event.role != "user" {
            let selected = choice
            Button(selected.plain ? "整えて表示" : "そのままの文字で表示", systemImage: "text.alignleft") {
                select(selected) { $0.togglePlain() }
            }
        }
    }
    @ViewBuilder private var toolCount: some View {
        EmptyView()
    }
    private func machineLabel(_ kind: String) -> String {
        ["task-notification": "作業通知", "system-reminder": "システムからの補足", "command-name": "コマンド",
         "command-message": "コマンドメッセージ", "local-command-stdout": "コマンド出力",
         "user-prompt-submit-hook": "送信時の処理", "context-summary": "会話の引き継ぎ"] [kind] ?? kind
    }
}
struct TalkStatusLine: View {
    let status: TalkSessionStatus?
    var body: some View {
        if let status, !status.line.isEmpty {
            Text(status.line).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("talk.status")
        }
    }
}
struct TalkThinkingView: View {
    let motion: MotionSettings
    let agent: String
    var starting = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 8) {
            Text(starting ? "\(agent) を起動しています" : "\(agent) が考えています")
            TimelineView(.periodic(from: .now, by: reduceMotion ? 86400 : 0.1)) { timeline in
                HStack(spacing: 4) {
                    ForEach(0..<3) { i in
                        let phase = timeline.date.timeIntervalSinceReferenceDate / motion.values.talkThinkingPeriod * 2 * Double.pi
                        Circle().frame(width: 5, height: 5)
                            .opacity(reduceMotion ? 0.6 : 0.3 + 0.7 * (sin(phase - Double(i) * 0.7) + 1) / 2)
                    }
                }
            }.frame(width: 24).accessibilityHidden(true)
        }.font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier(starting ? "talk.starting" : "talk.thinking")
    }
}
/// Sends the PC still holds for this seat that no bubble on this phone stands for
/// (sent from the web, or before the app was reopened). Drawn as the same faded
/// 送信中 bubble; finished ones are in the talk itself, so they are not listed
/// (before 2026-12-11 every reservation of the last 14 days sat here under 予約).
struct TalkReservationList: View {
    @Bindable var store: TalkStore
    var inline = false
    static let failureShownFor: TimeInterval = 30 * 60
    private var reservations: [TalkReservation] {
        let linked = Set(store.localMessages.compactMap(\.reservationID)).union(store.retriedReservations)
        let launched = Set(store.launch?.messages.map(\.id) ?? [])
        return store.reservations.filter { record in
            guard !linked.contains(record.id), !launched.contains(record.id) else { return false }
            switch record.status {
            case "pending", "delivering": return true
            case "failed", "expired":
                guard let at = TalkActivity.date(record.updatedAt ?? record.createdAt) else { return false }
                return Date.now.timeIntervalSince(at) < Self.failureShownFor
            default: return false
            }
        }
    }
    var body: some View {
        if !reservations.isEmpty {
            VStack(alignment: .trailing, spacing: 12) {
                ForEach(reservations) { record in
                    let waiting = record.status == "pending" || record.status == "delivering"
                    VStack(alignment: .trailing, spacing: 4) {
                        TalkEventView(event: .init(role: "user", ts: record.createdAt ?? "", text: record.text),
                                      agent: store.agent, showsHeader: false, imageBase: store.base)
                            .opacity(waiting ? 0.55 : 1)
                        HStack(spacing: 6) {
                            if waiting { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                            Text(Copy.reservationStatus(record))
                            if record.status == "pending" && record.reserveReason != "confirming" {
                                Button("やめる") { Task { await store.cancelReservation(record.id) } }
                                    .disabled(store.canceling.contains(record.id))
                                    .accessibilityIdentifier("talk.reservation.stop")
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }.accessibilityIdentifier("talk.reservations")
        }
    }
}
struct TalkAskCard: View {
    let ask: TalkAsk
    let busy: Bool
    /// The server said this question may be answered in free text.
    let freeTextAllowed: Bool
    let keep: (TalkAskFreeEntry?) -> Void
    let reveal: (Duration) -> Void
    let confirm: (TalkAskAnswer) -> Void
    @State private var selected: Set<Int>
    @State private var freeChosen: Bool
    @State private var freeText: String
    @FocusState private var typing: Bool
    private let questionKey: String
    /// A rebuilt card takes the keyboard back only if the box had it before the rebuild.
    private let restoreFocus: Bool
    init(ask: TalkAsk, busy: Bool, freeTextAllowed: Bool = false, entry: TalkAskFreeEntry? = nil,
         keep: @escaping (TalkAskFreeEntry?) -> Void, reveal: @escaping (Duration) -> Void,
         confirm: @escaping (TalkAskAnswer) -> Void) {
        self.ask = ask; self.busy = busy; self.keep = keep; self.reveal = reveal; self.confirm = confirm
        let offered = ask.offersFreeText(serverAllows: freeTextAllowed)
        self.freeTextAllowed = offered
        let key = TalkAnswerCopy.questionKey(ask)
        questionKey = key
        let restored = offered && entry?.key == key ? entry : nil
        restoreFocus = restored?.focused == true
        _freeChosen = State(initialValue: restored?.chosen ?? false)
        _freeText = State(initialValue: restored?.text ?? "")
        _selected = State(initialValue: restored?.chosen == true ? [] : Set(ask.visibleOptions.filter {
            TalkAsk.choosable($0) && $0.checked == true
        }.compactMap(\.index)))
    }
    private var check: TalkAskFreeText.Check { TalkAskFreeText.check(freeText) }
    /// Typing is the answer only while the server (in the current reply) still allows it.
    private var typedMode: Bool { freeChosen && freeTextAllowed }
    private var canConfirm: Bool {
        if ask.kind == "review" { return true }
        return typedMode ? check.text != nil : !selected.isEmpty
    }
    /// `focused` is passed when the caller has just set `typing` (the new value is not readable yet).
    private func remember(focused: Bool? = nil) {
        keep(freeChosen || !freeText.isEmpty
             ? TalkAskFreeEntry(key: questionKey, text: freeText, chosen: freeChosen, focused: focused ?? typing) : nil)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("確認してください").font(PocketType.name)
            if let tabs = ask.tabs, tabs.count > 1 {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(tabs.enumerated()), id: \.offset) { _, tab in
                            Text((tab.answered == true ? "✓ " : "") + (tab.label ?? ""))
                                .font(.caption).fontWeight(tab.active == true ? .bold : .regular)
                        }
                    }
                }
            } else if let header = ask.header { Text(header).font(.caption).foregroundStyle(.secondary) }
            if ask.kind == "review" {
                Text("回答を確認").font(PocketType.text)
                Text(TalkAnswerCopy.review).font(.caption).foregroundStyle(.secondary)
                ForEach((ask.review_answers ?? [:]).keys.sorted(), id: \.self) { key in
                    VStack(alignment: .leading) {
                        Text(key).font(PocketType.name)
                        Text(ask.review_answers?[key] ?? "").font(PocketType.text)
                    }
                }
            } else {
                Text(ask.question ?? "").font(PocketType.text).lineSpacing(PocketType.lineSpacing)
                if ask.multi_select == true { Text("複数選択できます").font(.caption).foregroundStyle(.secondary) }
                ForEach(Array(ask.visibleOptions.enumerated()), id: \.offset) { i, option in
                    if TalkAsk.freeTextRow(option, allowed: freeTextAllowed) {
                        freeTextRow()
                    } else {
                        optionRow(option, position: i)
                    }
                }
                if freeTextAllowed {
                    if ask.visibleOptions.contains(where: { $0.role == "chatAbout" }) {
                        Text(TalkAskFreeCopy.chatOnPC).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("talk.ask.chatOnPC")
                    }
                } else if ask.hasPCDraft {
                    Text(TalkAskFreeCopy.pcDraft).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("talk.ask.pcDraft")
                } else if ask.visibleOptions.contains(where: { $0.role == "unsupported" }) {
                    Text(TalkAnswerCopy.optionsOnPC).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("talk.ask.pcOnly")
                } else if ask.visibleOptions.contains(where: { !TalkAsk.choosable($0) }) {
                    Text(TalkAskFreeCopy.typeOnPC).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("talk.ask.pcOnly")
                }
            }
            Button(ask.kind == "review" ? "回答を送信" : "確定") {
                if typedMode, let text = check.text { confirm(.text(text)) } else { confirm(.choices(selected)) }
            }.buttonStyle(.borderedProminent).controlSize(.large).frame(minHeight: 44).disabled(busy || !canConfirm)
                .id(TalkAskReveal.id)
        }.padding(14).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("talk.ask")
    }
    @ViewBuilder private func optionRow(_ option: TalkAsk.Option, position i: Int) -> some View {
        let key = option.index ?? i
        let chosen = selected.contains(key)
        Button {
            freeChosen = false; typing = false
            if ask.multi_select == true {
                if !selected.insert(key).inserted { selected.remove(key) }
            } else { selected = [key] }
            remember(focused: false)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(option.label ?? "").font(PocketType.text)
                    if let detail = option.description { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }.padding(10).frame(minHeight: 44).background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).disabled(busy || !TalkAsk.choosable(option))
            .accessibilityAddTraits(chosen ? .isSelected : [])
    }
    @ViewBuilder private func freeTextRow() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                selected = []; freeChosen = true; typing = true
                remember(focused: true)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: freeChosen ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                    Text(TalkAskFreeCopy.rowTitle).font(PocketType.text)
                    Spacer(minLength: 0)
                }.padding(10).frame(minHeight: 44).background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).disabled(busy).accessibilityIdentifier("talk.ask.freeRow")
                .accessibilityAddTraits(freeChosen ? .isSelected : [])
            if freeChosen {
                TextField(TalkAskFreeCopy.placeholder, text: $freeText, axis: .vertical)
                    .lineLimit(2...6).font(PocketType.text).focused($typing).disabled(busy)
                    .textInputAutocapitalization(.never)
                    .padding(10).frame(minHeight: 44, alignment: .topLeading)
                    .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: freeText) { _, _ in remember() }
                    // The confirm button is brought above the keyboard when the box gets the focus and
                    // when it grows by a line, not on every character.
                    .onChange(of: typing, initial: true) { was, now in
                        // The field may be inserted already focused. A restored
                        // field starts unfocused until onAppear takes it back.
                        guard was || now else { return }
                        remember(focused: now)
                        if now { reveal(.milliseconds(450)) }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                        if typing && old > 0 && new > old { reveal(.milliseconds(60)) }
                    }
                    .accessibilityHint(TalkAskFreeCopy.newlineNote)
                    .accessibilityIdentifier("talk.ask.freeText")
                if let reason = check.reason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("talk.ask.freeReason")
                }
                // Spoken once, as the box's hint; the visible line is for people who look.
                Text(TalkAskFreeCopy.newlineNote).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }.onAppear { if restoreFocus && freeChosen && !busy { typing = true } }
    }
}
struct LaunchTalkStatus: View {
    let launch: LaunchTalk
    let store: TalkStore

    var status: String? {
        if let ended = store.ended { return launch.hasLaunchBubbles ? ended : nil }
        switch launch.phase {
        case .creating: return "PC にタブを作成中"
        case .booting: return "\(launch.agentName) を起動中"
        case .ready: return store.loaded ? nil : "履歴を読み込み中"
        case .failed(let reason): return reason
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let status { Text(status).accessibilityIdentifier("talk.launch.status") }
            if launch.hasServerReservations && (launch.record.failure != nil || store.ended != nil) {
                Text("送信中の文は PC で届く可能性があります。")
            }
            if launch.slow && (launch.phase == .creating || launch.phase == .booting) {
                Text("起動に時間がかかっています").accessibilityIdentifier("talk.launch.slow")
            }
            if launch.checkingRestart {
                Text("前回のタブを確認しています。")
            }
            if launch.canRestart {
                if launch.restartNeedsWarning {
                    Text(LaunchTalk.duplicateWarning)
                }
                Button("もう一度起動") { launch.restart() }
                    .accessibilityIdentifier("talk.launch.restart")
            }
            if let notice = store.visibleNotices.retention {
                Text(notice)
            } else if launch.storageError {
                Text("この iPhone に保存できませんでした。")
            }
            if launch.receiptDelayed {
                Text("送信の状態を確認しています。")
            }
        }.font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, status == nil ? 0 : 6)
    }
}

struct LaunchReservationActions: View {
    let message: LaunchTalk.Message
    let launch: LaunchTalk

    var body: some View {
        if launch.canCancel(message) {
            Button("やめる") { Task { await launch.cancelReservation(message.id) } }
                .disabled(launch.canceling.contains(message.id))
                .accessibilityIdentifier("talk.launch.message.cancel")
        }
        if let error = launch.cancellationErrors[message.id], message.mayStillArrive {
            Text(error)
            Button("送信の状態を確認") { Task { await launch.recheckReservation(message.id) } }
                .disabled(launch.canceling.contains(message.id))
        }
    }
}

struct LaunchFollowUpStatus: View {
    let message: LaunchTalk.FollowUp
    let launch: LaunchTalk

    var body: some View {
        if launch.sendingFollowUp == message.id {
            Text("送信中")
        } else if let refusal = message.refusal {
            Text(refusal)
            Button("コピー") { UIPasteboard.general.string = message.text }
            Button("この iPhone の記録から消す") { launch.removeFollowUp(message.id) }
        } else if message.deliveryUnconfirmed {
            Text("送信を確認できませんでした。PC で届いたか確認してください。")
            Button("PC で確認した文を消す") { launch.removeFollowUp(message.id) }
        } else {
            Text(waitingMessage).accessibilityIdentifier("talk.launch.followUp.wait")
            Button("やめる") { launch.removeFollowUp(message.id) }
        }
    }

    private var waitingMessage: String {
        if launch.hasPending { return "先に送った文の結果を待っています。アプリを開いている間に送ります。" }
        return launch.followUpWaitNotice ?? "順番に送っています。アプリを開いている間に送ります。"
    }
}

struct LaunchMessageStatus: View {
    let message: LaunchTalk.Message
    let launch: LaunchTalk
    let ended: Bool
    @State private var copyNotice: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack {
                Text(message.deliveryLabel(connected: launch.sessionID != nil))
                    .accessibilityIdentifier("talk.launch.message.status")
                if message.definitelyUnsent || (!message.attempted && message.receipt == nil && (ended || launch.record.failure != nil)) {
                    Button(message.definitelyUnsent ? "コピー" : "送信を止めてコピー") {
                        if let text = launch.copyableText(message.id) {
                            UIPasteboard.general.string = text
                            copyNotice = nil
                        } else {
                            let notice = launch.storageError
                                ? "保存できなかったため、コピーできませんでした。"
                                : "コピーできませんでした。PC で届いたか確認してください。"
                            copyNotice = notice
                            UIAccessibility.post(notification: .announcement, argument: notice)
                        }
                    }
                    .accessibilityIdentifier("talk.launch.message.copy")
                }
            }
            if let copyNotice { Text(copyNotice).accessibilityIdentifier("talk.launch.message.copyNotice") }
            if message.mayStillArrive && (ended || launch.record.failure != nil) {
                Text("PC で届く可能性があります。送り直す前に、送信をやめるか、PC で届いたか確認してください。")
            } else if !message.unresolved && !message.delivered && !message.definitelyUnsent {
                Text("送り直す前に、PC で届いたか確認してください。")
            }
            LaunchReservationActions(message: message, launch: launch)
        }
        .font(.caption).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct TalkDeliveryView: View {
    let message: TalkLocalMessage
    let agent: String
    let showsHeader: Bool
    var imageBase: String? = nil
    var stop: (() -> Void)? = nil
    let retry: () -> Void
    var body: some View {
        // The message this belongs to now sits on the right, so its delivery
        // state follows it rather than floating back to the left margin.
        VStack(alignment: .trailing, spacing: 4) {
            TalkEventView(event: .init(role: "user", ts: message.createdAt.ISO8601Format(), text: message.text),
                          agent: agent, showsHeader: showsHeader, imageBase: imageBase)
                .opacity(message.waiting ? 0.55 : 1)
            TalkSendStatusLine(message: message, retry: retry, stop: stop)
        }.accessibilityIdentifier("talk.local.message")
    }
}
/// 2026-12-11: before and after a send differ only by this line and the bubble's
/// fade. The four-step progress row and the reservation wording are gone.
struct TalkSendStatusLine: View {
    let message: TalkLocalMessage
    let retry: () -> Void
    var stop: (() -> Void)? = nil
    static let stopAfter: TimeInterval = 10
    static let reasonAfter: TimeInterval = 20
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { clock in
            let waited = clock.date.timeIntervalSince(message.createdAt)
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 6) {
                    if message.waiting {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    } else if message.status == "delivered" {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                    }
                    Text(Copy.sendHeadline(message)).accessibilityIdentifier("talk.local.status")
                    if message.dryRun { Text("DRY") }
                    if message.retryAllowed { Button("やり直す", action: retry).accessibilityIdentifier("talk.local.retry") }
                    // Say why the button is missing, so a failed line is not a dead end.
                    else if message.conflicted { Text("ほかの発言が入ったため再送しません") }
                    if let stop, message.canStop, waited >= Self.stopAfter {
                        Button("やめる", action: stop).accessibilityIdentifier("talk.local.stop")
                    }
                }
                if message.waiting {
                    if waited >= Self.reasonAfter, let reason = Copy.sendWaitReason(message.waitReason) {
                        Text(reason).accessibilityIdentifier("talk.local.reason")
                    }
                } else if let reason = message.reasonLine, message.status != "sendFailed" || message.ambiguous {
                    Text(reason).accessibilityIdentifier("talk.local.reason")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }
}
