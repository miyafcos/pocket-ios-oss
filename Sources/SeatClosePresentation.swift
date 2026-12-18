import SwiftUI

struct SeatCloseVisibility: Equatable {
    let notice: Bool
    let confirmation: Bool

    init(visible: Bool, allowsConfirmation: Bool = true, scenePhase: ScenePhase = .active) {
        notice = visible && scenePhase != .background
        confirmation = notice && allowsConfirmation
    }
}

struct SeatClosePresentation: ViewModifier {
    @Bindable var store: PocketStore
    let source: SeatCloseSource
    var bottomPadding: CGFloat = 12
    var isVisible = true
    var allowsConfirmation = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var appeared = false
    @State private var registeredVisibility = SeatCloseVisibility(visible: false)

    private var sourceVisible: Bool {
        guard isVisible else { return false }
        switch source {
        case .activity: return store.navigationPath.isEmpty
        case .search: return store.navigationPath.last == .search
        case .background: return store.navigationPath.last == .background
        case .talk, .launchTalk: return store.navigationPath.last == source.talkDestination
        case .drawer: return true // The drawer supplies its measured visibility.
        }
    }

    private var visibility: SeatCloseVisibility {
        SeatCloseVisibility(visible: sourceVisible, allowsConfirmation: allowsConfirmation, scenePhase: scenePhase)
    }

    private var isTalk: Bool { source.talkDestination != nil }

    private func updateVisibility(_ value: SeatCloseVisibility) {
        // Expire old values before enabling the SwiftUI presenter on re-entry.
        store.setSeatCloseSource(source, visible: value.notice, confirmationVisible: value.confirmation)
        registeredVisibility = value
    }

    func body(content: Content) -> some View {
        let visible = registeredVisibility.notice && visibility.notice
        let confirmationVisible = registeredVisibility.confirmation && visibility.confirmation
        let confirmation = store.seatCloseConfirmation.flatMap { confirmationVisible && $0.source == source ? $0 : nil }
        content
            .onAppear { appeared = true; updateVisibility(visibility) }
            .onDisappear { appeared = false; updateVisibility(SeatCloseVisibility(visible: false)) }
            .onChange(of: visibility) { _, value in
                if appeared { updateVisibility(value) }
            }
            .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
                get: { confirmationVisible && store.seatCloseConfirmation?.source == source },
                set: { shown in
                    if !shown, let confirmation { store.cancelSeatCloseConfirmation(confirmation.id) }
                }
            ), titleVisibility: .visible, presenting: confirmation) { prompt in
                Button("閉じる", role: .destructive) { store.confirmSeatClose(prompt) }
                // iOS 26 popovers omit cancel-role actions; keep this button visible.
                Button("キャンセル") { store.cancelSeatCloseConfirmation(prompt.id) }
            } message: { prompt in Text(prompt.busy.message) }
            .overlay(alignment: .topLeading) {
                if SeatCloseStubFixture.active {
                    TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                        Text(SeatCloseStubFixture.receipts).font(.system(size: 8)).padding(2)
                            .background(.regularMaterial).accessibilityIdentifier("seat.close.stub.requests")
                    }.allowsHitTesting(false)
                }
            }
            .overlay(alignment: isTalk ? .top : .bottom) {
                if let notice = store.seatCloseNotice, visible && notice.source == source {
                    Text(notice.message).font(.footnote).padding(10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(isTalk ? .top : .bottom, isTalk ? 12 : bottomPadding)
                        .accessibilityIdentifier("seat.close.notice")
                        .task(id: notice.id) {
                            try? await Task.sleep(for: .seconds(3))
                            if !Task.isCancelled { store.clearSeatCloseNotice(notice.id) }
                        }
                }
            }
    }
}

struct SeatCloseMenuItem: View {
    @Bindable var store: PocketStore
    let seat: ConversationSeat
    let source: SeatCloseSource
    var separated = false

    var body: some View {
        if SeatCloseTarget(seat) != nil {
            if separated { Divider() }
            Button("閉じる", systemImage: "xmark", role: .destructive) {
                store.requestSeatClose(seat, source: source)
            }.accessibilityIdentifier("seat.close.menu")
        }
    }
}

struct TalkSeatCloseMenuItems: View {
    let pocket: PocketStore?
    let sessionID: String
    let source: SeatCloseSource

    var body: some View {
        if let pocket {
            let seat = pocket.conversationSnapshot().seats.first { Destination.tab($0.tab) == .talk(sessionID) }
            // A missing row retains a disabled action; file rows never offer closing.
            if seat.map({ SeatCloseTarget.isTerminal($0) }) != false {
                Divider()
                Button("会話を閉じる", systemImage: "xmark", role: .destructive) {
                    if let seat { pocket.requestSeatClose(seat, source: source) }
                }
                .disabled(seat.flatMap(SeatCloseTarget.init) == nil)
                .accessibilityIdentifier("talk.close")
            }
        }
    }
}

struct TalkSeatClosePresentation: ViewModifier {
    let pocket: PocketStore?
    let source: SeatCloseSource

    func body(content: Content) -> some View {
        if let pocket { content.modifier(SeatClosePresentation(store: pocket, source: source)) }
        else { content }
    }
}
