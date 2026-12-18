import SwiftUI
import UIKit

struct TalkScreen: View {
    private let sessionID: String
    private let base: String
    private let motion: MotionSettings
    private let pocket: PocketStore?
    private let launch: LaunchTalk?
    private let closeSource: SeatCloseSource
    @State private var store: TalkStore?
    // `.task` runs again when another screen is pushed over this one and then
    // popped before the store exists. Take the tap mark once, on the first run.
    @State private var openingTap: PocketMetrics.Instant?
    @State private var tookOpeningTap = false

    init(sessionID: String, base: String, motion: MotionSettings, pocket: PocketStore? = nil,
         launch: LaunchTalk? = nil, closeSource: SeatCloseSource? = nil) {
        self.sessionID = sessionID
        self.base = base
        self.motion = motion
        self.pocket = pocket
        self.launch = launch
        self.closeSource = closeSource ?? .talk(sessionID)
    }

    var body: some View {
        if let store {
            // Keep the type and construction of the full room out of the
            // cold navigation-shell update.
            AnyView(TalkRoomScreen(store: store, motion: motion, pocket: pocket, closeSource: closeSource))
        } else {
            Color(uiColor: .systemBackground)
                .accessibilityHidden(true)
                .task {
                    if !tookOpeningTap { openingTap = TalkOpen.take(); tookOpeningTap = true }
                    await TalkDisplayTurn.wait()
                    guard !Task.isCancelled, store == nil else { return }
                    store = TalkStore(sessionID: sessionID, base: base, launch: launch, openingTap: openingTap)
                }
        }
    }
}

// A queued main block alone can run before UIKit finishes applying a push.
// Resume after a display tick so two cold layout phases cannot coalesce.
@MainActor final class TalkDisplayTurn: NSObject {
    private var link: CADisplayLink?
    private var continuation: CheckedContinuation<Void, Never>?

    static func wait() async {
        let turn = TalkDisplayTurn()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(); return }
                turn.continuation = continuation
                let link = CADisplayLink(target: turn, selector: #selector(displayTick(_:)))
                turn.link = link
                link.add(to: .main, forMode: .common)
            }
        } onCancel: {
            Task { @MainActor in turn.finish() }
        }
    }

    @objc private func displayTick(_ link: CADisplayLink) {
        link.invalidate()
        DispatchQueue.main.async { self.finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }
}

private struct TalkRoomScreen: View {
    let store: TalkStore
    let motion: MotionSettings
    let pocket: PocketStore?
    let closeSource: SeatCloseSource
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showRename = false
    @State private var showJump = false
    @State private var nativeMounted = false

    var body: some View {
        Group {
            if let recovery = store.agyRecovery {
                recoveryView(recovery)
            } else {
                talkView
            }
        }
        .onAppear {
            store.launch?.setVisible(true)
            store.answerScreenActive = scenePhase == .active
        }
        .onChange(of: scenePhase) { _, phase in store.answerScreenActive = phase == .active }
        .onDisappear {
            store.launch?.setVisible(false)
            store.roomLeft()
        }
        .task(id: store.launch?.sessionID) { store.bindLaunchSession() }
        .onChange(of: store.launch?.followUpDeliveryRevision) { _, revision in
            if scenePhase == .active && revision != nil { store.refreshAfterLaunchFollowUp() }
        }
        .task(id: "\(scenePhase)-\(store.sessionID)") {
            if scenePhase == .active { await store.runWhileActive() }
        }
    }

    private func recoveryView(_ recovery: TalkStore.AgyRecovery) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(recovery.notice).font(PocketType.text)
                    .accessibilityIdentifier("talk.agyRecovery.notice")
                if let destination = recovery.destination {
                    NavigationLink(value: destination) {
                        Text(destination == .terminal(store.sessionID) ? "端末を開く" : "会話を開く")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("talk.agyRecovery.open")
                }
                if !store.draft.isEmpty {
                    Text("下書き").font(.headline)
                    Text(store.draft).font(PocketType.text).textSelection(.enabled)
                        .accessibilityIdentifier("talk.agyRecovery.draft")
                    Button("下書きをコピー") {
                        UIPasteboard.general.string = store.draft
                        store.announce("下書きをコピーしました。")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle(store.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var currentName: String {
        pocket?.conversationSnapshot().seats.first(where: { Destination.tab($0.tab) == .talk(store.sessionID) })?.name ?? store.title
    }

    private var talkView: some View {
        Group {
            if nativeMounted {
                TalkNativeContainer(store: store, motion: motion)
            } else {
                Color(uiColor: .systemBackground).accessibilityHidden(true)
            }
        }
            .task {
                guard !nativeMounted else { return }
                // Let the navigation chrome lay out before building the
                // native composer, rather than forcing both into one update.
                await TalkDisplayTurn.wait()
                guard !Task.isCancelled else { return }
                nativeMounted = true
            }
            .winConnectionBand()
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 8) {
                        AppIdentityMark(mark: store.agentMark, size: 30)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(store.modelLine).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("talk.model")
                            if store.offersSpecSwitch {
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay { if store.offersSpecSwitch { TalkSpecMenu(store: store) } }
                        if store.dryRun { Text("DRY").font(.caption.weight(.semibold)).accessibilityIdentifier("talk.dry") }
                    }.dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                    if let notice = store.specNotice {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 6)
                            .accessibilityIdentifier("talk.spec.notice")
                    }
                    if let launch = store.launch {
                        LaunchTalkStatus(launch: launch, store: store)
                    }
                    if let pocket, !store.sessionID.isEmpty {
                        ConversationTalkHeader(pocket: pocket, sessionID: store.sessionID,
                                               suppressWorking: store.freshAwaitingInput || store.freshBlank)
                    }
                }.background(Color(uiColor: .systemBackground))
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .tint(Color("Accent"))
            .preferredColorScheme(TalkLaunch.evidenceAppearance)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(currentName)
                        .font(.headline).lineLimit(1)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("目印から探す", systemImage: "list.bullet.indent") { showJump = true }
                        TalkSeatRenameMenuItem(pocket: pocket, sessionID: store.sessionID) { showRename = true }
                        TalkSeatCloseMenuItems(pocket: pocket, sessionID: store.sessionID, source: closeSource)
                    } label: { Label("その他", systemImage: "ellipsis") }
                    .accessibilityIdentifier("talk.more")
                }
            }
            .onChange(of: showJump) { _, shown in if shown { store.setAnswerCover(.jump, true) } }
            .onChange(of: showRename) { _, shown in if shown { store.setAnswerCover(.rename, true) } }
            .onChange(of: pocket?.seatCloseConfirmation?.source == closeSource, initial: true) { _, shown in
                store.setAnswerCover(.seatClose, shown)
            }
            .sheet(isPresented: $showJump, onDismiss: { store.setAnswerCover(.jump, false) }) {
                TalkJumpView(entries: TalkJump.entries(store.rows)) { id in
                    TalkJumpRequest.post(id, in: store)
                }
            }
            .sheet(isPresented: $showRename, onDismiss: { store.setAnswerCover(.rename, false) }) {
                SeatRenameSheet(current: currentName) { label in
                    _ = pocket?.renameSeat(sessionID: store.sessionID, label: label, source: closeSource, talk: store)
                }
            }
            .modifier(TalkScreenReview(store: store))
            .modifier(TalkSeatClosePresentation(pocket: pocket, source: closeSource))
            .onChange(of: store.deliveryRevision) { motion.talkDelivered() }
            .onChange(of: store.failureRevision) { motion.talkFailed() }
            .onChange(of: store.questionRevision) { motion.talkQuestion() }
            .onChange(of: store.replyRevision) { motion.talkReplied() }
    }
}
// Separate modal buttons keep a second tap on the normal send arrow from
// accepting a newly presented decision. Swiping down is also a cancellation.
private struct TalkScreenReview: ViewModifier {
    let store: TalkStore

    func body(content: Content) -> some View {
        let item = store.screenReview
        content.sheet(item: Binding(get: { item }, set: { value in
            if value == nil, let item { store.cancelScreenReview(item.id) }
        })) { review in
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Label("送信前に PC の画面を確認", systemImage: "display")
                            .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        Text(review.screen.reason)
                            .accessibilityIdentifier("talk.review.reason")
                        VStack(alignment: .leading, spacing: 8) {
                            Text("PC の画面下部").font(.headline)
                            Text(review.timeLabel).font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("talk.review.time")
                            Text(verbatim: review.preview)
                                .font(.system(.callout, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                                .accessibilityIdentifier("talk.review.rows")
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("送る文").font(.headline)
                            Text(verbatim: review.text).fixedSize(horizontal: false, vertical: true)
                        }
                        Text("質問や許可の画面が閉じ、入力欄が空のときだけ送ってください。送信前にもう一度画面を読み取ります。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20).padding(.top, 12)
                }
                Divider()
                VStack(spacing: 10) {
                    Button {
                        Task { await store.sendFromScreenReview(review.id) }
                    } label: {
                        Text("この画面で送る").frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("talk.review.send")
                    Button(role: .cancel) { store.cancelScreenReview(review.id) } label: {
                        Text("送らない").frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.bordered).accessibilityIdentifier("talk.review.cancel")
                }
                .font(.headline).padding(.horizontal, 20).padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .presentationDragIndicator(.visible)
            .tint(Color("Accent"))
        }
    }
}

private struct TalkNativeContainer: UIViewControllerRepresentable {
    let store: TalkStore
    let motion: MotionSettings
    @Environment(\.openDesk) private var openDesk
    func makeUIViewController(context: Context) -> TalkViewController { TalkViewController(store: store, motion: motion, openDesk: openDesk) }
    func updateUIViewController(_ controller: TalkViewController, context: Context) {
        controller.updateComposer()
    }
}

struct TalkTranscriptView: View {
    let motion: MotionSettings
    @Bindable var store: TalkStore
    let openDesk: DeskOpenAction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let scrolling: TalkScrollCoordinator
    @State private var rowList = TalkRowList()
    @State private var firstPaint = true
    @State private var newCount = 0
    @State private var unreadCursor = TalkUnreadCursor()
    @State private var opener: FileOpener?
    @State private var documentTalkAfterDismissal: DocumentAskTalkRoute?

    func askCard(for ask: TalkAsk, fingerprint: String) -> TalkAskCard {
        let displayedAgy = store.snapshot?.agyIdentity
        let requestID = store.question?.answerRequestID
        let target = store.keyboardTarget
        return TalkAskCard(ask: ask, busy: !store.canAnswer,
                           freeTextAllowed: store.question?.freeTextAllowed == true,
                           entry: store.askFreeEntry(for: ask),
                           keep: { entry in
                               // The store carries a draft across fingerprints of the
                               // same question. An obsolete card must not overwrite it.
                               guard store.question?.fingerprint == fingerprint, store.question?.answerRequestID == requestID else { return }
                               let hadFocus = store.askFreeEntry(for: ask)?.focused == true
                               store.keepAskFreeEntry(entry)
                               if hadFocus && entry?.focused != true { scrolling.cancelReveal() }
                           }, reveal: { delay in
                               TalkAskReveal.request(after: delay, in: store, question: fingerprint)
                           }) { answer in
            Task {
                guard store.question?.answerRequestID == requestID, store.keyboardTarget == target,
                      let current = store.question?.ask,
                      TalkAnswerCopy.questionKey(current) == TalkAnswerCopy.questionKey(ask) else { return }
                await store.answer(answer, fingerprint: fingerprint, displayedAgy: displayedAgy)
            }
        }
    }

    var revisionAnimation: Animation? {
        // An older page is laid out without animation: its anchor holds the place.
        store.selectionCardOpen || scrolling.historyReadActive || store.loadingOlder || scrolling.olderLanded
            ? nil : motion.talkEventAnimation
    }

    var body: some View {
        let _ = TalkTranscriptMetrics.bodyEvaluated(store)
        let launchLinks = store.launchLinks
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                // SwiftUI can rebuild this closure independently of the body's getter.
                let _ = TalkTranscriptMetrics.contentBuilt(store)
                let layout = scrolling.layout
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) { // Resolve actual row heights before initial/keyboard bottom anchoring.
                        notices // The session status line already sits under the navigation title.
                        history(proxy: proxy)
                        // Saved lines are drawn before the snapshot arrives; the
                        // snapshot then merges into them by stableKey, so nothing
                        // on screen jumps or disappears when it lands.
                        if let snapshot = store.snapshot, store.showsStartupClock {
                            TalkStartingWork(startedAt: store.seatStartedAt,
                                             showsEmpty: snapshot.source == "transcript")
                        }
                        if let fresh = store.freshStart {
                            TalkFreshStartView(start: fresh, startedAt: store.seatStartedAt,
                                               sessionID: store.sessionID, agentSessionID: store.snapshot?.agentSessionId,
                                               appKind: store.snapshot?.appKind)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: max(0, geometry.size.height - 28 - (fresh.awaitingInput ? 0 : 36)))
                                .transition(motion.talkInsertion)
                        } else if let snapshot = store.snapshot, snapshot.source != "transcript", store.freshScreen == nil {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(Copy.talkTerminalFallback(snapshot.reason))
                                    .font(PocketType.text).foregroundStyle(.secondary)
                                ScrollView(.horizontal) {
                                    Text((snapshot.lines ?? []).joined(separator: "\n"))
                                        .font(.system(.footnote, design: .monospaced))
                                        .fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                                }
                            }.accessibilityIdentifier("talk.fallback")
                        } else {
                            // The rows are their own view, compared before it is rebuilt: this
                            // closure also reads the snapshot, live work, cards and the scroll
                            // owner, and rebuilding every row of the room for each of those cost
                            // 0.2 s at 500 messages and 0.8 s at 2,000 (2026-12-12).
                            // Not `.equatable()`: EquatableView is one element, which would make
                            // the rows one scroll target and lay them out with default spacing.
                            rowList.view(TalkTranscriptRows(store: store, scrolling: scrolling, motion: motion,
                                                            agent: store.agent, memory: store.viewMemory, imageBase: store.base,
                                                            launch: store.launch, ended: store.ended != nil, launchLinks: launchLinks,
                                                            width: geometry.size.width))
                        }
                        if let launch = store.launch {
                            ForEach(store.launchBubbles(excluding: launchLinks)) { message in
                                VStack(alignment: .trailing, spacing: 4) {
                                    TalkEventView(event: .init(role: "user", ts: message.createdAt.ISO8601Format(),
                                                              text: message.text),
                                                  agent: store.agent, showsHeader: true, imageBase: store.base)
                                    LaunchMessageStatus(message: message, launch: launch, ended: store.ended != nil)
                                }.accessibilityIdentifier("talk.local.message")
                            }
                        }
                        if let launch = store.launch {
                            ForEach(launch.followUps) { message in
                                VStack(alignment: .trailing, spacing: 4) {
                                    TalkEventView(event: .init(role: "user", ts: message.createdAt.ISO8601Format(),
                                                              text: message.text), agent: store.agent, showsHeader: true, imageBase: store.base)
                                    LaunchFollowUpStatus(message: message, launch: launch)
                                }.font(.caption).frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                        if store.snapshot != nil {
                            ForEach(store.localMessages.filter { $0.originCursor == nil }) { message in
                                // A bubble of one's own draws no name line, so nothing is worked out
                                // for it here (that rebuilt every row of the room for each bubble).
                                TalkDeliveryView(message: message, agent: store.agent, showsHeader: true,
                                                 imageBase: store.base, stop: message.reservationID.map { id in
                                                     { Task { await store.cancelReservation(id) } }
                                                 }) {
                                    Task { await store.submit(message.text, retryID: message.id) }
                                }.id(message.id).transition(motion.talkInsertion)
                                    .onAppear { store.bubbleAppeared(message.id) }
                            }
                            if store.freshBlank {
                                TalkThinkingView(motion: motion, agent: store.agent, starting: true)
                            } else if let work = store.work, work.isLive, !store.freshAwaitingInput {
                                TalkLiveWork(work: work, sending: store.sending)
                            } else if store.work == nil && store.thinking {
                                TalkThinkingView(motion: motion, agent: store.agent)
                            }
                            TalkReservationList(store: store, inline: true).id("talk.reservations")
                        }
                        if let warning = store.terminalNotice {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(warning).fixedSize(horizontal: false, vertical: true)
                                if let target = store.newTerminalTarget {
                                    Button("この送り先を選ぶ") { store.selectTerminal(target) }
                                        .buttonStyle(.bordered).disabled(store.sending || store.asking || store.answerChecking)
                                        .accessibilityIdentifier("talk.terminal.choose")
                                }
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        }
                        if let notice = store.answerNotice {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(notice).font(PocketType.text).fixedSize(horizontal: false, vertical: true)
                                if !store.asking && (store.showAnswerPCButton || store.canReturnAfterPCCheck
                                                     || notice == TalkAnswerCopy.submittedWaiting) {
                                    if notice != TalkAskFreeCopy.left && notice != TalkAnswerCopy.submittedWaiting {
                                        Text(TalkAnswerCopy.pcCheck).font(PocketType.text)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Button { openDesk(width: geometry.size.width) } label: {
                                        Label("PC の画面", systemImage: "display").frame(minHeight: 30)
                                    }.buttonStyle(.bordered).accessibilityIdentifier("talk.selection.pc")
                                }
                                if store.asking || store.answerChecking {
                                    ProgressView()
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel(store.asking ? "回答を送っています" : "回答の状態を確認しています")
                                        .accessibilityIdentifier("talk.ask.progress")
                                } else {
                                    let ticket = store.answerCheckTicket
                                    Button("もう一度確かめる") {
                                        Task { await store.recheckAnswer(ticket) }
                                    }.frame(minHeight: 44).accessibilityIdentifier("talk.ask.recheck")
                                    if store.canReturnAfterPCCheck {
                                        Button("PC で確認したのでトークに戻る") { store.returnAfterPCCheck() }
                                            .frame(minHeight: 44).accessibilityIdentifier("talk.ask.return")
                                    }
                                }
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(alignment: .topTrailing) {
                                    if let steps = store.answerSteps, let action = steps.action {
                                        Button { steps.advance() } label: {
                                            Color.clear.frame(width: 44, height: 44).contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("次へ")
                                        .accessibilityIdentifier("talk.stub." + action)
                                    }
                                }
                                .accessibilityElement(children: .contain).accessibilityIdentifier("talk.ask.status")
                                .onScrollVisibilityChange(threshold: 0.01) { store.answerCardVisible = $0 }
                                .onDisappear { store.answerCardVisible = false }
                        }
                        let displayedAgy = store.snapshot?.agyIdentity
                        let target = store.keyboardTarget
                        if store.hideAnswerControls {
                            // A terminal prompt can ask for a recheck. Show it when
                            // the reader can act, without restoring the old keypad.
                            if !store.answerChecking, !store.showAnswerPCButton,
                               let pending = store.question?.pending, pending.source == "terminal",
                               let explanation = pending.questions?.first?.question {
                                Text(explanation.replacingOccurrences(of: "状態を取り直してください", with: "もう一度確かめてください"))
                                    .font(PocketType.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else if !store.answerNeedsPC, let ask = store.question?.ask,
                                  let fingerprint = store.question?.fingerprint {
                            askCard(for: ask, fingerprint: fingerprint).id(fingerprint).id(store.question?.answerRequestID)
                        } else if let picker = store.picker {
                            TalkPickerCard(picker: picker, busy: store.pickerSending,
                                           availableHeight: max(44, geometry.size.height - 28),
                                           key: { value in Task { await store.pickerKey(value, displayed: picker, displayedAgy: displayedAgy, target: target) } },
                                           row: { value in Task { await store.pickerRow(value, displayed: picker, displayedAgy: displayedAgy, target: target) } },
                                           painted: { store.pickerPainted() })
                                .id(picker.fingerprint ?? picker.title)
                                .modifier(TalkSelectionPosition(store: store))
                        } else if !store.showAnswerPCButton && (store.dialog != nil || store.pendingQuestion != nil) {
                            TalkSelectionFallbackCard(dialog: store.dialog, pending: store.pendingQuestion,
                                                      busy: store.pickerSending, enterArmed: store.dialogEnterArmed,
                                                      availableHeight: max(44, geometry.size.height - 28),
                                                      key: { [displayed = store.dialog] value in
                                                          Task { await store.dialogKey(value, displayed: displayed, displayedAgy: displayedAgy, target: target) }
                                                      }, openPC: {
                                                          openDesk(width: geometry.size.width)
                                                      }).modifier(TalkSelectionPosition(store: store))
                        }
                        // The end of the room. In DRY it is addressable, so a
                        // measurement can ask where the end actually sits rather
                        // than guessing from the last message of some kind.
                        Color.clear.frame(height: 1).id("talk.bottom")
                            .accessibilityElement()
                            .accessibilityIdentifier(TalkLaunch.measuring ? "talk.end" : "")
                            .accessibilityHidden(!TalkLaunch.measuring)
                    }.padding(.horizontal, PocketLayout.leading).padding(.top, 12).padding(.bottom, 16)
                        .coordinateSpace(name: "talk.content")
                        .modifier(TalkReadingAccess())
                }
                .accessibilityIdentifier("talk.transcript")
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                    if layout == scrolling.layout { store.viewMemory.visibleRows = ids }
                    scrolling.visibleRowsChanged(ids, in: layout)
                }
                .onReceive(TalkJumpRequest.requests(for: store)) { value in
                    guard let id = TalkJumpRequest.row(value), store.rows.contains(where: { $0.id == id }) else { return }
                    scrolling.alignRowTop(id, moving: true)
                    let operation = scrolling.operation
                    withAnimation(motion.talkEventAnimation, completionCriteria: .removed) {
                        proxy.scrollTo(id, anchor: .top)
                    } completion: { scrolling.didMove(operation) }
                }
                .onReceive(NotificationCenter.default.publisher(for: TalkAskReveal.notification, object: store)) { value in
                    // The box asks a moment after it gets the keyboard; a reader who began
                    // moving the room since then is not pulled back to the button (B19).
                    guard let askedAt = TalkAskReveal.askedAt(value),
                          value.userInfo?["question"] as? String == store.question?.fingerprint,
                          scrolling.allowsReveal(askedAt: askedAt) else { return }
                    scrolling.beginReveal()
                    let operation = scrolling.operation
                    withAnimation(motion.talkEventAnimation, completionCriteria: .removed) {
                        proxy.scrollTo(TalkAskReveal.id, anchor: .bottom)
                    } completion: { scrolling.didMove(operation) }
                }
                .scrollDismissesKeyboard(.interactively)
                .animation(revisionAnimation, value: store.revision)
                .modifier(TalkHistoryRefresh(scrolling: scrolling))
                // Alignment only affects a transcript shorter than its viewport.
                // The first-frame declaration precedes native attachment; all
                // subsequent bottom placement belongs to the coordinator.
                .defaultScrollAnchor(store.freshStart == nil ? .bottom : .top, for: .alignment)
                .defaultScrollAnchor(store.freshStart == nil ? .bottom : .top, for: .initialOffset)
                .onScrollPhaseChange { _, phase in
                    let intent: TalkFollowState.Phase
                    switch phase {
                    case .idle: intent = .idle
                    case .tracking: intent = .tracking
                    case .interacting: intent = .dragging
                    case .decelerating: intent = .decelerating
                    case .animating: intent = .animating
                    @unknown default: intent = .idle
                    }
                    scrolling.phaseChanged(intent)
                }
                .onChange(of: store.selectionCardOpen) { _, open in scrolling.pickerChanged(open: open) }
                .onChange(of: scrolling.nearBottom) { _, near in if near { newCount = 0 } }
                .onChange(of: store.followingNewest) { _, following in if following { newCount = 0 } }
                .overlay(alignment: .top) {
                    if let notice = store.cachedNotice {
                        Text(notice)
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 6)
                            .accessibilityIdentifier("talk.cachedNotice")
                    }
                }
                .overlay {
                    if let ended = store.ended, store.launch?.hasLaunchBubbles != true {
                        VStack(spacing: 12) {
                            Text(store.title).font(.title2.weight(.semibold))
                            Text(ended).font(PocketType.text).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(.systemBackground))
                        .accessibilityIdentifier("talk.ended")
                    }
                }
                .overlay(alignment: .top) {
                    if TalkLaunch.measuring { TalkScrollDiagnostics(store: store, scrolling: scrolling) }
                }
                .overlay(alignment: .topLeading) {
                    if TalkLaunch.measuring && LaunchTalkStubFixture.launchActive {
                        // Redrawn on its own: the screen no longer shows when a launch
                        // message is registered, so tests read the count here (2026-12-11).
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            Text("reservations=\(LaunchTalkStubFixture.reservationPostCount)")
                                .font(.caption2).opacity(0.05).allowsHitTesting(false)
                                .accessibilityIdentifier("talk.launch.stub")
                        }
                    }
                    if TalkSelectStubFixture.active {
                        VStack {
                            Text(TalkSelectStubFixture.debugText(revision: store.revision))
                                .accessibilityIdentifier("talk.select.stub")
                            Text(TalkSelectMetrics.shared.debug + " skills=\(store.slash.skillEntries.count)")
                                .accessibilityIdentifier("talk.select.debug")
                                .accessibilityValue(store.waitingForReceipt && store.dialog != nil ? "held-dialog" : "")
                        }.font(.caption2).dynamicTypeSize(.large).opacity(0.02).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) {
                    if newCount > 0 && !scrolling.nearBottom {
                        Button("新着 \(newCount) 件", systemImage: "arrow.down") {
                            newCount = 0
                            scrolling.followNewest()
                        }.font(.footnote).buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding(8)
                    }
                }
                .onChange(of: launchLinks, initial: true) { _, links in
                    store.launch?.historyDisplayed(links)
                }
                .onChange(of: store.messageCount) { old, new in
                    if new > old {
                        newCount = 0
                        scrolling.followNewest()
                    }
                }
                // The transcript is mounted a display turn after the room opens
                // (TalkViewController.scheduleTranscriptMount), and the first page
                // often lands before that: the change from 0 was then never seen,
                // firstPaint stayed set, and the first new line after opening was
                // taken for it and never counted (and the evidence rows were never
                // placed). Run once on mount when there is already something to paint.
                // New lines count from the first history the reader could see, which
                // may be a saved copy drawn at revision 0 (TalkUnreadCursor).
                .onChange(of: store.revision, initial: true) {
                    guard store.freshStart == nil else { return }
                    let added = unreadCursor.added(store.arrivals, generation: store.historyGeneration,
                                                   history: store.showsHistory)
                    guard store.revision > 0 else { return }
                    if firstPaint && TalkLaunch.evidenceFlag("-PocketEvidenceTools"),
                       let tools = store.rows.first(where: { if case .tools = $0.kind { true } else { false } }) {
                        scrolling.readOlder()
                        proxy.scrollTo(tools.id, anchor: .top)
                        scrolling.alignRowTop(tools.id)
                    } else if firstPaint && TalkLaunch.evidenceFlag("-PocketEvidenceTable"),
                              let table = store.rows.first(where: {
                                  guard case .event(let event) = $0.kind, event.role != "user" else { return false }
                                  return TalkMarkdown.parse(event.text).contains {
                                      if case .table = $0 { return true }
                                      return false
                                  }
                              }) {
                        scrolling.readOlder()
                        proxy.scrollTo(table.id, anchor: .top)
                        scrolling.alignRowTop(table.id)
                    } else if firstPaint && TalkLaunch.evidenceFlag("-PocketEvidenceHeader"),
                              let message = store.rows.last(where: {
                                  if case .event(let event) = $0.kind {
                                      return $0.showsHeader && TalkMachineMessage.kind(event.text) == nil
                                  }
                                  return false
                              }) {
                        scrolling.readOlder()
                        proxy.scrollTo(message.id, anchor: .top)
                        scrolling.alignRowTop(message.id)
                    } else {
                        if firstPaint || store.followingNewest { scrolling.requestFollow() }
                        // Nothing is added by the page that set the baseline, so a first
                        // paint only counts lines that came after a saved copy was drawn.
                        if !store.followingNewest, added > 0 { newCount += added }
                    }
                    firstPaint = false
                }
            }
        }.background(Color(uiColor: .systemBackground)).tint(Color("Accent"))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if store.freshStart != nil {
                    Text("最初のメッセージを送ると、ここから会話が始まります")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, PocketLayout.leading).padding(.top, 8).padding(.bottom, 10)
                        .background(Color(uiColor: .systemBackground))
                        .accessibilityIdentifier("talk.fresh.hint")
                }
            }
            .environment(\.openURL, OpenURLAction { url in
                // Ask the server what the file is before deciding where it goes:
                // a PDF or an image is drawn here, a docx is handed to iOS.
                if url.scheme == "pocketpath", url.host == "file",
                   let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value {
                    let value = opener ?? FileOpener(base: store.base)
                    opener = value
                    Task { await value.open(path) }
                    return .handled
                }
                return .systemAction(TalkLinks.rewriteHub(url))
            })
            .onChange(of: opener?.route != nil) { _, shown in if shown { store.setAnswerCover(.file, true) } }
            .sheet(item: Binding(get: { opener?.route }, set: { if $0 == nil { opener?.clear() } }), onDismiss: {
                store.setAnswerCover(.file, false)
                let open = documentTalkAfterDismissal
                documentTalkAfterDismissal = nil
                open?()
            }) { route in
                FileRouteView(route: route) { opener?.clear() }
                    .environment(\.documentAskSheetTalk, DocumentAskSheetTalk { open in
                        documentTalkAfterDismissal = open
                        opener?.clear()
                    })
            }
            // A named file, opened on launch, so the routing can be looked at
            // without a tappable path having to exist in today's transcript.
            .task {
                guard TalkLaunch.dryRun, let path = TalkLaunch.argument("-PocketEvidenceFile"),
                      TalkLaunch.argument("-PocketEvidenceTalk") == store.sessionID else { return }
                let value = opener ?? FileOpener(base: store.base)
                opener = value
                await value.open(path)
            }
            .overlay(alignment: .bottom) {
                if opener?.busy == true {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("ファイルを開いています").font(.footnote)
                    }.padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule()).padding(.bottom, 24)
                        .accessibilityIdentifier("file.busy")
                }
            }
    }
    @ViewBuilder private var notices: some View {
        if let error = store.visibleNotices.transcriptError {
            Text(error).font(PocketType.text).foregroundStyle(.secondary).accessibilityIdentifier("talk.mutationError")
        }
        // With saved lines on screen the room is not blank, so no spinner: the
        // line above the history says it is being brought up to date.
        if store.launch == nil && store.loading && !store.loaded && store.rows.isEmpty { ProgressView("トークを読み込んでいます") }
        // Nothing on screen, nothing on the way, nothing to report: the room
        // used to sit there grey and silent, and from the outside that reads as
        // "it will not open" (2026-09-19). Say what the room knows and give it
        // a way back, whatever left it idle.
        if store.idle {
            VStack(alignment: .leading, spacing: 8) {
                Text("この会話をまだ読み込んでいません。")
                Button("読み込む") { Task { await store.refresh() } }
            }.font(PocketType.text).foregroundStyle(.secondary)
                .accessibilityIdentifier("talk.idle")
                .onAppear { store.noteIdle() }
        }
        if let error = store.error, store.ended == nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(error)
                if store.loaded { Text("前回取得した内容を表示しています。") }
                else { Text("読み直しています") }
                Button("再読み込み") { Task { await store.refresh() } }.disabled(store.loading)
            }.font(PocketType.text).foregroundStyle(.secondary)
        }
        ForEach(store.ancillaryErrors.keys.sorted(), id: \.self) { key in
            Text(store.ancillaryErrors[key] ?? "").font(.caption).foregroundStyle(.secondary)
        }
        if store.work == nil && (store.snapshot?.agentStatusStale == true || store.snapshot?.screenObserved == false) {
            Text("状態を観測できていません").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var historyLabel: some View {
        HStack(spacing: 6) {
            if store.loadingOlder { ProgressView().controlSize(.mini) }
            Text(store.loadingOlder ? "読み込み中…" : "さらに読む")
        }.frame(minHeight: 20).font(.footnote)
    }
    @ViewBuilder private func history(proxy: ScrollViewProxy) -> some View {
        let saved = store.seededFromCache > 0
        if store.snapshot?.source == "transcript" || (saved && store.snapshot == nil) {
            VStack(spacing: 8) {
                // Reserve the actual label at the current text size. Neither
                // confirmation nor the first automatic page can shift the copy.
                if store.snapshot == nil {
                    historyLabel.hidden()
                } else if store.atStart {
                    ZStack {
                        historyLabel.hidden()
                        Text("履歴の先頭です").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    // The place is kept by the controller, which holds the scroll
                    // view: scrollTo on the proxy never moved it (see the note on
                    // transcriptScroll), so the room used to land at its end.
                    // Scrolling up asks for the page on its own (2026-12-12); the
                    // button stays for a room too short to scroll and after a failure.
                    Button {
                        Task.immediate { await scrolling.loadHistory(.button) }
                    } label: { historyLabel }
                        .disabled(!scrolling.canReadManually)
                        .accessibilityIdentifier("talk.older")
                }
                if let error = store.olderError { Text(error).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity).padding(.vertical, 8)
        }
    }
    private static let probing = TalkLaunch.measuring && TalkScrollStubFixture.active
    static func measuresForProbe(_ row: TalkTimeline.Row, rows: [TalkTimeline.Row]) -> Bool {
        guard probing else { return false }
        if row.id == rows.last?.id { return true }
        guard case .event(let event) = row.kind, let cursor = event.cursor else { return false }
        return cursor == 3 || cursor == 41 || cursor == 43 || cursor == 45
    }

}

// The action depends on the owner, not on the current page. Recreating it
// in the reader closure changes the refresh environment of every Text.
private struct TalkHistoryRefresh: ViewModifier {
    let scrolling: TalkScrollCoordinator
    func body(content: Content) -> some View {
        content.refreshable { await scrolling.loadHistory(.pull) }
    }
}

/// Capture reference identity while building a view. Its equality witness can
/// run on any executor and must never inspect the owners' mutable state.
struct TalkRowContext: Equatable, Sendable {
    let store: TalkStore
    let scrolling: TalkScrollCoordinator
    let memory: TalkViewMemory
    let launch: LaunchTalk?
    let agent: String
    let imageBase: String?
    let ended: Bool
    private struct Identity: Equatable, Sendable {
        let store, scrolling, memory: ObjectIdentifier
        let launch: ObjectIdentifier?
    }
    private let identity: Identity

    init(store: TalkStore, scrolling: TalkScrollCoordinator, memory: TalkViewMemory, launch: LaunchTalk?,
         agent: String, imageBase: String?, ended: Bool) {
        self.store = store; self.scrolling = scrolling; self.memory = memory; self.launch = launch
        self.agent = agent; self.imageBase = imageBase; self.ended = ended
        identity = Identity(store: ObjectIdentifier(store), scrolling: ObjectIdentifier(scrolling),
                            memory: ObjectIdentifier(memory), launch: launch.map(ObjectIdentifier.init))
    }
    static func == (a: Self, b: Self) -> Bool {
        a.identity == b.identity && a.agent == b.agent && a.imageBase == b.imageBase && a.ended == b.ended
    }
}

// SwiftUI may compare a fresh row view without calling its equality
// witness. Give the parent one stable reference for equal inputs. The
// rows themselves still observe page, reporter and neighbor changes.
@MainActor private final class TalkRowList {
    private final class Input {
        let rows: TalkTranscriptRows
        init(_ rows: TalkTranscriptRows) { self.rows = rows }
    }
    private struct Content: View {
        let input: Input
        var body: some View { input.rows }
    }
    private var last: Input?

    func view(_ rows: TalkTranscriptRows) -> some View {
        if let last, last.rows == rows { return Content(input: last) }
        let input = Input(rows)
        last = input
        return Content(input: input)
    }
}

/// The transcript's rows. The view it sits in is rebuilt for many things the rows
/// do not draw (the snapshot, live work, cards, the scroll owner); the rows are
/// rebuilt only for what they read here: the rows themselves, the page and
/// conversation their frames are stamped with, and which of them report a frame.
struct TalkTranscriptRows: View, Equatable {
    nonisolated let context: TalkRowContext
    let motion: MotionSettings
    nonisolated private let motionID: ObjectIdentifier
    nonisolated let launchLinks: [Int: LaunchTalk.Message]
    nonisolated let width: CGFloat

    init(store: TalkStore, scrolling: TalkScrollCoordinator, motion: MotionSettings, agent: String,
         memory: TalkViewMemory, imageBase: String?, launch: LaunchTalk?, ended: Bool,
         launchLinks: [Int: LaunchTalk.Message], width: CGFloat = 0) {
        context = TalkRowContext(store: store, scrolling: scrolling, memory: memory, launch: launch,
                                 agent: agent, imageBase: imageBase, ended: ended)
        self.motion = motion; motionID = ObjectIdentifier(motion)
        self.launchLinks = launchLinks; self.width = width
    }
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.motionID == b.motionID && a.context == b.context && a.launchLinks == b.launchLinks && a.width == b.width
    }
    var body: some View {
        let store = context.store, scrolling = context.scrolling, memory = context.memory
        let _ = TalkTranscriptMetrics.rowsBuilt(store)
        let rows = store.rows
        let layout = scrolling.layout
        // Once per pass, not once per row: a room that opens on a long run of tool
        // turns searched for its first message from every row.
        let reporting = scrolling.reportingIDs(of: rows)
        let owners = memory.sections.owners
        let reports = reporting.reduce(into: [String: Set<String>]()) { reports, id in
            if let part = owners[id] { reports[part, default: []].insert(id) }
        }
        let kept = memory.markNeighbors.union(memory.visibleRows.compactMap { owners[$0] })
        ForEach(memory.sections.parts) { part in
            let ids = reports[part.id] ?? []
            SectionRows(parent: self, part: part, ids: ids, report: ids.isEmpty ? nil : layout, keep: kept.contains(part.id))
        }
    }

    // An unrelated hold or page must not re-enter every section's body. The
    // parent describes the common inputs. Only the named rows get a page stamp.
    private struct SectionRows: View, Equatable {
        let parent: TalkTranscriptRows
        let part: TalkRowSections.Part
        let ids: Set<String>
        let report: TalkScrollCoordinator.Layout?
        let keep: Bool

        nonisolated static func == (a: Self, b: Self) -> Bool {
            a.part === b.part && a.keep == b.keep && a.ids == b.ids && a.report == b.report && a.parent == b.parent
        }
        var body: some View {
            let pinned = keep || report != nil || part.recordsReviewFrames() || (!parent.launchLinks.isEmpty && part.rows.contains {
                TalkTranscriptRows.launchMessage($0, in: parent.launchLinks) != nil
            })
            if part.hasContent {
                TalkRowSection(part: part, pinned: pinned, agent: parent.context.agent, imageBase: parent.context.imageBase,
                               width: parent.width, generation: parent.context.memory.generation) { rows }
            } else {
                // An empty VStack still charges a gap on both sides.
                rows
            }
        }
        private var rows: some View {
            ForEach(part.rows) { row in
                let reports = ids.contains(row.id)
                TalkMeasuredRow(row: row, context: parent.context,
                                launchMessage: TalkTranscriptRows.launchMessage(row, in: parent.launchLinks),
                                report: reports ? report : nil,
                                probe: reports && TalkTranscriptView.measuresForProbe(row, rows: parent.context.store.rows))
                    .id(row.id).transition(parent.motion.talkInsertion)
                    .onAppear { parent.context.store.rowAppeared() }
            }
        }
    }
    private static func launchMessage(_ row: TalkTimeline.Row, in links: [Int: LaunchTalk.Message]) -> LaunchTalk.Message? {
        guard case .event(let event) = row.kind, let cursor = event.cursor else { return nil }
        return links[cursor]
    }
}

// Prepending must not regroup yesterday's messages. Keep one surviving row
// on the same boundary, even when a page both adds history and gets new output.
struct TalkRowSections {
    typealias Row = TalkTimeline.Row
    static let capacity = 16
    struct Extent: Equatable {
        let height, viewport: CGFloat
        let distant: Bool
    }
    final class Part: Identifiable, Sendable {
        @MainActor var extent: Extent?
        let rows: [Row]
        #if DEBUG
        @MainActor var willReserve: (() -> Void)?
        #endif
        var id: String { rows[0].id }
        let hasContent: Bool
        init(_ rows: ArraySlice<Row>) {
            self.rows = Array(rows)
            hasContent = rows.contains { if case .tools = $0.kind { false } else { true } }
        }
        func recordsReviewFrames(when active: Bool = TalkScrollStubFixture.reviewPages) -> Bool {
            active && rows.contains { row in
                guard case .event(let event) = row.kind, let cursor = event.cursor else { return false }
                return (1...100).contains(cursor)
            }
        }
    }
    private(set) var parts: [Part] = []

    // A mark can be the last row of its section. Bring back a viewport on
    // either side before the scroll owner moves, including at the two ends.
    @MainActor func kept(visible: [String], target: String?) -> Set<String> {
        var ids = Set(visible.compactMap { owners[$0] })
        guard let target, let section = owners[target],
              let index = parts.firstIndex(where: { $0.id == section }) else { return ids }
        ids.insert(section)
        for step in [-1, 1] {
            var i = index + step, covered: CGFloat = 0
            while parts.indices.contains(i) {
                let part = parts[i]
                ids.insert(part.id)
                if let extent = part.extent {
                    covered += extent.height
                    if covered >= extent.viewport { break }
                }
                i += step
            }
        }
        return ids
    }

    // History.add can only change the leading tool group, first day and first
    // message at a prepend, or the last tool group at an append. Keep independent
    // immutable buffers for all the other sections. A revision can edit anywhere.
    private(set) var owners: [String: String] = [:]
    private var firstDay: Int?, firstMessage: Int?
    private var count = 0

    mutating func update(_ rows: [Row], change: TalkTimeline.History.Change) {
        var range = parts.indices
        let slices: [ArraySlice<Row>]
        let head = max(firstDay ?? 0, firstMessage ?? 0)
        if change == .prepended, rows.count >= count, head + 1 < parts.count {
            // Everything after the last possibly affected section is an intact suffix.
            let end = rows.count - count + parts[0].rows.count + head * Self.capacity
            range = 0..<(head + 1)
            slices = Self.chunks(rows[..<end], first: end % Self.capacity)
        } else if change == .appended, rows.count >= count, let tail = parts.last {
            range = (parts.count - 1)..<parts.count
            slices = Self.chunks(rows[(count - tail.rows.count)...], first: 0)
        } else {
            slices = split(rows)
        }
        if range.lowerBound == 0 { firstDay = nil; firstMessage = nil }
        // A jump can be requested before the next geometry action. Carry
        // the measurement through a rebuild only for the same immutable rows.
        var previous: [String: Part] = [:]
        for part in parts[range] {
            previous[part.id] = part
            for row in part.rows { owners[row.id] = nil }
        }
        let replacements = slices.map { slice in
            if let part = previous[slice[slice.startIndex].id], part.rows.elementsEqual(slice) { return part }
            return Part(slice)
        }
        for (offset, part) in replacements.enumerated() {
            let index = range.lowerBound + offset
            for row in part.rows {
                owners[row.id] = part.id
                switch row.kind {
                case .day: if firstDay == nil { firstDay = index }
                case .event: if firstMessage == nil { firstMessage = index }
                case .tools: break
                }
            }
        }
        parts.replaceSubrange(range, with: replacements)
        count = rows.count
    }

    private var origin: (id: String, index: Int, count: Int)?

    mutating func split(_ rows: [Row]) -> [ArraySlice<Row>] {
        guard !rows.isEmpty else { origin = nil; return [] }
        let index: Int
        if let origin, let kept = [origin.index, origin.index + rows.count - origin.count]
            .first(where: { rows.indices.contains($0) && rows[$0].id == origin.id })
            ?? rows.firstIndex(where: { $0.id == origin.id }) {
            index = kept
        } else {
            // A date or a tool group may change identity at the join.
            index = rows.firstIndex { if case .event = $0.kind { true } else { false } } ?? 0
        }
        origin = (rows[index].id, index, rows.count)
        return Self.chunks(rows[...], first: index % Self.capacity)
    }
    private static func chunks(_ rows: ArraySlice<Row>, first: Int) -> [ArraySlice<Row>] {
        var result: [ArraySlice<Row>] = []
        if first > 0 { result.append(rows.prefix(first)) }
        for start in stride(from: rows.startIndex + first, to: rows.endIndex, by: capacity) {
            result.append(rows[start..<min(rows.endIndex, start + capacity)])
        }
        return result
    }
}

extension EnvironmentValues {
    @Entry var keepTalkRows = false
    #if DEBUG
    // Test the transcript's wiring without changing system-wide settings.
    @Entry var testSpeakScreen: Bool?
    @Entry var testVoiceOver: Bool?
    #endif
}

/// Observe system changes once for the transcript, not once per section.
private struct TalkReadingAccess: ViewModifier {
    private static var active: Bool {
        UIAccessibility.isSpeakScreenEnabled
    }
    @State private var keepRows = Self.active
    #if DEBUG
    @Environment(\.testSpeakScreen) private var testSpeakScreen
    #endif
    func body(content: Content) -> some View {
        content.environment(\.keepTalkRows, keepRows)
            .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.speakScreenStatusDidChangeNotification)) { _ in
                #if DEBUG
                if let testSpeakScreen { keepRows = testSpeakScreen; return }
                #endif
                keepRows = Self.active
            }
    }
}

// Geometry samples cross isolation independently of the generic content view.
private extension TalkRowSections {
    struct SizeKey: Equatable {
        let generation: Int
        let width: CGFloat
        let typeSize: DynamicTypeSize
        let weight: LegibilityWeight?
        let locale: Locale
        let agent: String
        let imageBase: String?
    }
    struct Measured: Equatable {
        let key: SizeKey
        let part: Part
        let height: CGFloat
        static func == (a: Self, b: Self) -> Bool {
            a.part === b.part && a.height == b.height && a.key == b.key
        }
    }
    // A different part or size key needs a fresh action even when the
    // replacement's real rows occupy exactly the same space.
    struct Sample: Equatable {
        let measured: Measured
        let extent: Extent
    }
}

/// Leave the exact space once the section is far outside the scroll view.
/// Its first layout, changes of content or typography, and the rows the scroll
/// owner is asking about all use the real views, never estimated heights.
struct TalkRowSection<Content: View>: View {
    let part: TalkRowSections.Part
    private var rows: [TalkTimeline.Row] { part.rows }
    let pinned: Bool
    let agent: String
    let imageBase: String?
    let width: CGFloat
    var generation: Int = 0
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.legibilityWeight) private var weight
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityVoiceOverEnabled) private var systemVoiceOver
    #if DEBUG
    @Environment(\.testVoiceOver) private var testVoiceOver
    private var voiceOver: Bool { testVoiceOver ?? systemVoiceOver }
    #else
    private var voiceOver: Bool { systemVoiceOver }
    #endif
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.keepTalkRows) private var keepRows

    @State private var measured: TalkRowSections.Measured?

    var body: some View {
        let mayReserve = !pinned && !voiceOver && !switchControl && !keepRows
        let key = TalkRowSections.SizeKey(generation: generation, width: width, typeSize: typeSize,
                                          weight: weight, locale: locale, agent: agent, imageBase: imageBase)
        Group {
            if mayReserve, let measured,
               part === measured.part, key == measured.key {
                Color.clear.frame(height: measured.height).accessibilityHidden(true)
            } else {
                VStack(alignment: .leading, spacing: 10) { content() }
                    .scrollTargetLayout()
            }
        }
        .onGeometryChange(for: TalkRowSections.Sample?.self) { [part] proxy in
            guard let bounds = proxy.bounds(of: .scrollView(axis: .vertical)), bounds.height > 0 else { return nil }
            let band = bounds.insetBy(dx: 0, dy: -bounds.height * 2)
            let extent = TalkRowSections.Extent(height: proxy.size.height, viewport: bounds.height,
                                               distant: mayReserve && (band.minY > proxy.size.height || band.maxY < 0))
            return .init(measured: .init(key: key, part: part, height: extent.height), extent: extent)
        } action: { sample in
            if part.extent != sample?.extent { part.extent = sample?.extent }
            guard let sample, sample.extent.distant, sample.extent.height > 0, mayReserve, canReserveHeight else {
                if measured != nil { measured = nil }
                return
            }
            guard measured != sample.measured else { return }
            #if DEBUG
            part.willReserve?()
            #endif
            measured = sample.measured
        }
    }

    // Talk photos always occupy a 220 by 280 slot, even before the first
    // download or after eviction. Only disclosures keep local expansion state.
    private var canReserveHeight: Bool {
        !rows.contains { row in
            guard case .event(let event) = row.kind else { return false }
            return TalkMachineMessage.kind(event.text) != nil
        }
    }
}

/// One row. Compared by what it draws and whether (and for which page) it reports
/// its frame, so a pass over the rows redraws only the rows that changed.
struct TalkMeasuredRow: View, Equatable {
    nonisolated let row: TalkTimeline.Row
    nonisolated let context: TalkRowContext
    nonisolated let launchMessage: LaunchTalk.Message?
    /// Only a reporting row needs a new frame stamp on each prepend.
    nonisolated let report: TalkScrollCoordinator.Layout?
    nonisolated let probe: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.row == b.row && a.context == b.context && a.launchMessage == b.launchMessage
            && a.report == b.report && a.probe == b.probe
    }
    var body: some View {
        content.background {
            // An older page asked for on the way up is held by the first message
            // (tool-only rows draw nothing), which stays measured once it is not first.
            // Which rows report is the coordinator's rule, so it knows whose frames are current.
            if let report {
                let header = row.showsHeader, id = row.id, store = context.store, scrolling = context.scrolling
                Color.clear.onGeometryChange(for: TalkScrollCoordinator.Measurement.self) { geometry in
                    .init(layout: report, frame: geometry.frame(in: .named("talk.content")), showsHeader: header)
                } action: { value in
                    scrolling.rowContentFrameChanged(id: id, measurement: value)
                    TalkTranscriptMetrics.geometryAction(value.frame, rowID: id, store: store, coordinates: "content")
                    if probe { TalkTranscriptMetrics.record(value.frame, rowID: id, store: store) }
                }
            }
        }
    }
    @ViewBuilder private var content: some View {
        switch row.kind {
        case .day(let day):
            Text(day.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                .frame(maxWidth: .infinity).padding(.vertical, 4)
        case .tools:
            // Tool-only turns are not shown on the phone (owner, 2026-12-11).
            EmptyView()
        case .event(let event):
            TalkEventView(event: event, agent: context.agent, showsHeader: row.showsHeader, memory: context.memory,
                          imageBase: context.imageBase, rowID: row.id)
                .padding(.top, row.showsHeader ? 10 : 0)
            if let launchMessage, let launch = context.launch {
                LaunchMessageStatus(message: launchMessage, launch: launch, ended: context.ended)
            }
        }
    }
}

/// Keep measurement-only changes out of the transcript's content builder.
private struct TalkScrollDiagnostics: View {
    let store: TalkStore
    let scrolling: TalkScrollCoordinator
    var body: some View {
        Text("pin=\(store.followingNewest ? 1 : 0) near=\(scrolling.nearBottom ? 1 : 0) follows=\(scrolling.follows) moves=\(scrolling.moves) bodies=\(TalkTranscriptMetrics.count(store)) builds=\(TalkTranscriptMetrics.buildCount(store)) rev=\(store.revision) cached=\(store.seededFromCache) open=\(store.openMs ?? -1) paint=\(store.paintedAt ?? -1) answer=\(store.answeredAt ?? -1) echo=\(store.echoMs ?? -1) kept=\(store.settleKept) added=\(store.settleAdded) dropped=\(store.settleDropped) rowcount=\(store.rows.count) parses=\(TalkMarkdownCost.parses) parseMs=\(TalkMarkdownCost.micros / 1000) recv=\(store.receiveMs.suffix(6).map(String.init).joined(separator: ",")) \(PocketMetrics.overlay(revision: store.revision &+ store.deliveryRevision &+ store.localMessages.count)) stubtalk=\(PocketStub.talkRequests.withLock { $0 })")
            .font(.caption2).opacity(0.02)
            .accessibilityIdentifier("talk.debug").allowsHitTesting(false)
    }
}

/// Read-only outer geometry, enabled only for the offline position evidence.
private struct TalkSelectionPosition: ViewModifier {
    let store: TalkStore
    @ViewBuilder func body(content: Content) -> some View {
        if TalkLaunch.measuring && TalkScrollStubFixture.active {
            content.onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named("talk.content"))
            } action: { frame in TalkTranscriptMetrics.recordSelection(frame, store: store) }
        } else { content }
    }
}
