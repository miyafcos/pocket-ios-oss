import SwiftUI
import UIKit

struct PocketHome: View {
    @Bindable var store: PocketStore
    @Binding var selected: HomeTab
    let covered: Bool
    let navigate: (Destination) -> Void
    @State private var accountsRequest = 0
    @State private var openedPC = false

    var body: some View {
        TabView(selection: $selected) {
            ActivityView(store: store, navigate: navigate, showAccounts: {
                accountsRequest += 1
                selected = .pc
            })
                .tabItem { Label("アクティビティ", systemImage: "bell") }
                .tag(HomeTab.activity)
            Group {
                if openedPC || selected == .pc {
                    PCTabView(pocket: store, visible: PCStatusRules.isVisible(selected: selected,
                              pathEmpty: store.navigationPath.isEmpty, covered: covered), accountsRequest: accountsRequest)
                } else { Color.clear }
            }
                .tabItem { Label(PCStatusCopy.title, systemImage: "desktopcomputer") }
                .tag(HomeTab.pc)
        }
        .onChange(of: selected) { _, tab in if tab == .pc { openedPC = true } }
        .safeAreaInset(edge: .top, spacing: 0) { ConnectionBanner(store: store) }
        .winConnectionBand()
        .modifier(SeatRoleErrorToast(store: store, bottomPadding: 65))
        .modifier(SeatClosePresentation(store: store, source: .activity, bottomPadding: 65,
                                        isVisible: !covered, allowsConfirmation: selected == .activity))
    }
}

private struct SeatRoleErrorToast: ViewModifier {
    @Bindable var store: PocketStore
    let bottomPadding: CGFloat
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let message = store.roleError {
                Text(message).font(.footnote).padding(10)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, bottomPadding)
                    .accessibilityIdentifier("seat.role.error")
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { store.clearRoleError() }
                    }
            }
        }
    }
}

/// The existing native search field stays above the moved conversation list.
private struct ConversationSearchField: UIViewRepresentable {
    @Binding var query: String
    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }
    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = "席と会話を探す"
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        bar.searchTextField.font = .preferredFont(forTextStyle: .body)
        bar.searchTextField.adjustsFontForContentSizeCategory = true
        bar.searchTextField.accessibilityIdentifier = "conversation.search"
        return bar
    }
    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.query = $query
        if bar.text != query { bar.text = query }
    }
    @MainActor final class Coordinator: NSObject, UISearchBarDelegate {
        var query: Binding<String>
        init(query: Binding<String>) { self.query = query }
        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) { query.wrappedValue = searchText }
        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) { searchBar.setShowsCancelButton(true, animated: true) }
        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) { searchBar.setShowsCancelButton(false, animated: true) }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.searchTextField.resignFirstResponder() }
        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            query.wrappedValue = ""
            searchBar.text = ""
            searchBar.searchTextField.resignFirstResponder()
        }
    }
}

struct SeatAvatar: View {
    let seat: ConversationSeat
    var size: CGFloat = 44
    var body: some View {
        AppIdentityMark(mark: SessionPreview.agentMark(seat.tab), size: size)
    }
}

private struct ActivityHeading: View {
    let title: String
    let count: Int
    var body: some View {
        HStack(spacing: 7) {
            Text(title).fontWeight(.semibold)
            Text("\(count)").foregroundStyle(.secondary)
        }.font(.subheadline).textCase(nil).accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 4, trailing: 12))
    }
}

private struct ActivityRowLabel: View {
    let seat: ConversationSeat?
    let name: String
    let time: String
    let status: Text
    let preview: String
    var previewLimit: Int? = nil
    var parent: String? = nil
    var action: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let parent {
                Label(parent, systemImage: "arrow.turn.down.right")
                    .font(.caption2).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 28 + 8)
            }
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if let seat { SeatAvatar(seat: seat, size: parent == nil ? 28 : 22) }
                    else { Image(systemName: "bubble.left").frame(width: 28, height: 28) }
                }.activityRowPart("avatar").frame(width: 28, alignment: .trailing)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(name).font(.subheadline.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).fixedSize(horizontal: false, vertical: true)
                            .activityRowPart("name")
                        Spacer(minLength: 4)
                        Text(time).font(.caption2).foregroundStyle(.secondary).fixedSize()
                            .activityRowPart("time")
                    }
                    if let seat { AppIdentityLine(tab: seat.tab, activityStatus: status) }
                    else { status.activityRowPart("status") }
                    if !preview.isEmpty {
                        Text(SessionPreview.mask(preview)).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(previewLimit).fixedSize(horizontal: false, vertical: true)
                            .activityRowPart("body")
                    }
                    if let action {
                        Text(action).font(.footnote.weight(.semibold)).foregroundStyle(Color("Accent"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }.padding(.vertical, 5).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle()).accessibilityHidden(true)
    }
}

private struct ActivitySkeleton: View {
    var body: some View {
        ForEach(0..<6) { _ in
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(.quaternary).frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 9) {
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(height: 12)
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(maxWidth: 240).frame(height: 10)
                }.padding(.top, 4)
            }.padding(.vertical, 12).listRowSeparator(.hidden)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("読み込み中")
        .accessibilityIdentifier("activity.skeleton")
    }
}

struct ActivityEventSelection {
    struct Choice: Identifiable {
        let seat: ConversationSeat
        let title: String
        var id: String { seat.id }
    }
    var choices: [Choice] = []
    var unavailable = false

    mutating func select(_ event: ActivityEvent, in snapshot: ConversationSnapshot,
                         chooseMember: Bool = false) -> ConversationSeat? {
        let seats = event.tabIds.compactMap { snapshot.eventDestination($0) == nil ? nil : snapshot.byTab[$0] }
        choices = []
        unavailable = seats.isEmpty
        guard seats.count > 1 else { return seats.first }
        if !chooseMember, let talk = snapshot.limitTalk(event) { return talk }
        let names = Dictionary(grouping: seats, by: \.name)
        choices = seats.enumerated().map { index, seat in
            guard let same = names[seat.name], same.count > 1 else { return Choice(seat: seat, title: seat.name) }
            let workspace = seat.entry.workspaceName
            let duplicate = same.contains { $0.id != seat.id && $0.entry.workspaceName == workspace }
            let detail = duplicate ? "\(workspace)・\(index + 1)" : workspace
            return Choice(seat: seat, title: "\(seat.name)（\(detail)）")
        }
        return nil
    }
    mutating func resolve(_ choice: Choice, in snapshot: ConversationSnapshot) -> ConversationSeat? {
        guard let id = choice.seat.tab.tabId, let current = snapshot.byTab[id],
              let destination = snapshot.eventDestination(id), destination == Destination.tab(choice.seat.tab) else {
            unavailable = true
            return nil
        }
        return current
    }
}

struct ActivityView: View {
    @Bindable var store: PocketStore
    let navigate: (Destination) -> Void
    var showAccounts: () -> Void = {}
    @Environment(\.scenePhase) private var scenePhase
    @State private var clock = Date()
    @State private var contentVisible = false
    @State private var selection = ActivityEventSelection()
    @Environment(\.dynamicTypeSize) private var typeSize
    private let rowInsets = EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)

    var body: some View {
        let snapshot = store.conversationSnapshot(at: clock)
        let events = snapshot.visibleEvents(store.activity.events)
        let newCount = snapshot.visibleNewEventCount(store.activity)
        ScrollViewReader { proxy in
            List {
                if store.overview == nil {
                    if store.needsServerSetup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(Copy.setupTitle).font(.headline)
                            Text(Copy.setupBody).font(.subheadline)
                            Button(Copy.setupButton) { navigate(.settings) }
                                .accessibilityIdentifier("situation.setup.settings")
                        }.accessibilityIdentifier("situation.setup")
                    } else if store.noMirrorReason {
                        Text(PocketStore.mirrorMissingReason).font(.footnote)
                    } else if let error = store.overviewError {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                    } else { ActivitySkeleton() }
                } else {
                    movingSection(snapshot)

                    attentionSection(snapshot)

                    eventsSection(snapshot, events: events)
                }
            }
            .listStyle(.insetGrouped).contentMargins(.top, 0, for: .scrollContent)
            .listSectionSpacing(8)
            .environment(\.defaultMinListHeaderHeight, 0)
            .environment(\.defaultMinListRowHeight, 44)
            .accessibilityIdentifier("activity.list")
            .onChange(of: store.base) { _, _ in selection = ActivityEventSelection() }
            .confirmationDialog("開く席を選ぶ", isPresented: Binding(
                get: { !selection.choices.isEmpty }, set: { if !$0 { selection.choices = [] } }
            ), titleVisibility: .visible) {
                ForEach(selection.choices) { choice in
                    Button(choice.title) {
                        if let current = selection.resolve(choice, in: store.conversationSnapshot()) { open(current) }
                    }
                }
            }
            .alert("この席はすでに終了しています", isPresented: $selection.unavailable) {
                Button("閉じる", role: .cancel) {}
            }
            .overlay(alignment: .bottomTrailing) {
                if PocketMetrics.measuring {
                    Text(PocketMetrics.activityOverlay()).font(.system(size: 8))
                        .padding(3).background(.regularMaterial)
                        .accessibilityIdentifier("activity.debug").allowsHitTesting(false)
                }
            }
            .modifier(PocketPullRefresh(motion: store.motion) { await store.refreshOverview() })
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 12
            } action: { _, atTop in store.setActivityAtTop(atTop) }
            .onScrollPhaseChange { _, phase in store.setListInteracting(phase != .idle, at: clock) }
            .overlay(alignment: .top) {
                if newCount > 0 {
                    Button("新しい出来事 \(newCount) 件") {
                        store.showNewActivity()
                        proxy.scrollTo("activity.top", anchor: .top)
                    }.font(.subheadline).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                        .padding(8).accessibilityIdentifier("activity.new")
                }
            }
            .onDisappear { store.setListInteracting(false); contentVisible = false; PocketMetrics.situationVisibility(false, screen: "activity") }
            .onAppear { PocketMetrics.situationVisibility(true, screen: "activity") }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await Task.yield()
                if contentVisible {
                    PocketMetrics.activityRowAppeared(cached: store.overviewFromCache)
                    PocketMetrics.situationRowAppeared(cached: store.overviewFromCache)
                }
            }
            .task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    clock = .now
                }
            }
        }
    }
    private func movingSection(_ snapshot: ConversationSnapshot) -> some View {
        let large = typeSize.isAccessibilitySize
        let column = large ? GridItem(.flexible()) : GridItem(.adaptive(minimum: 150), spacing: 4)
        return Section {
            LazyVGrid(columns: [column], alignment: .leading, spacing: 3) {
                ForEach(snapshot.ordered(.moving)) { seat in
                    Button { open(seat) } label: {
                        HStack(spacing: 5) {
                            Circle().fill(.green).frame(width: 7, height: 7)
                            Text(seat.name).lineLimit(large ? nil : 1).fixedSize(horizontal: false, vertical: true)
                            let count = snapshot.workingChildren(seat).count
                            if count > 0 { Text("子 \(count)").fixedSize() }
                        }.font(.caption).foregroundStyle(.primary).padding(.horizontal, 8).padding(.vertical, 7)
                            .frame(maxWidth: .infinity, minHeight: large ? 44 : nil, alignment: .leading)
                            .background {
                                let fill = Color(uiColor: .secondarySystemGroupedBackground)
                                if large { RoundedRectangle(cornerRadius: 22).fill(fill) }
                                else { Capsule().fill(fill) }
                            }
                            .contentShape(Rectangle()).accessibilityHidden(true)
                    }.buttonStyle(.plain)
                        .accessibilityLabel(movingLabel(snapshot, seat))
                        .accessibilityIdentifier("activity.moving.\(seat.id)")
                }
            }.listRowInsets(rowInsets)
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                .onAppear { markContent(!snapshot.movingTalks.isEmpty) }
        } header: { ActivityHeading(title: "いま動いている", count: snapshot.movingTalks.count) }
        .id("activity.top")
    }

    private func attentionSection(_ snapshot: ConversationSnapshot) -> some View {
        Section {
            ForEach(snapshot.actionSeats) { seat in
                Button { open(seat) } label: {
                    ActivityRowLabel(seat: seat, name: seat.name,
                        time: ActivityTime.timestamp(seat.endedAt, now: snapshot.now),
                        status: Text(seat.attentionLabel).font(.caption.weight(.semibold))
                            .foregroundStyle(seat.needsAttention ? Color.orange : Color.secondary),
                        preview: seat.question)
                }.buttonStyle(.plain)
                    .accessibilityLabel(attentionLabel(snapshot, seat))
                    .listRowInsets(rowInsets)
                    .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
                    .accessibilityIdentifier("activity.attention.\(seat.id)")
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if SeatCloseTarget(seat) != nil {
                            Button { store.requestSeatClose(seat, source: .activity) } label: {
                                Label("閉じる", systemImage: "xmark")
                            }.tint(.red).accessibilityIdentifier("seat.close.\(seat.id)")
                        }
                    }
                    .contextMenu { SeatCloseMenuItem(store: store, seat: seat, source: .activity) }
                    .activityRowGeometry()
                    .onAppear { markContent(true) }
            }
        } header: { ActivityHeading(title: "要対応", count: snapshot.actionSeats.count) }
    }

    private func eventsSection(_ snapshot: ConversationSnapshot, events: [ActivityEvent]) -> some View {
        Section {
            if store.activitySupported == false {
                Text("この PC のサーバはまだ出来事に対応していません")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("activity.unsupported")
            } else {
                ForEach(events) { event in
                    if event.kind == "limit" {
                        let talk = snapshot.limitTalk(event)
                        VStack(alignment: .trailing, spacing: 0) {
                            eventButton(snapshot, event, talk: talk)
                            HStack {
                                if talk != nil {
                                    Button { openEvent(event) } label: {
                                        Text("開く席を選ぶ").frame(minHeight: 45).contentShape(Rectangle())
                                    }.accessibilityIdentifier("activity.event.\(event.id).choose")
                                    Spacer(minLength: 8)
                                }
                                Button(action: showAccounts) {
                                    Text("アカウント").frame(minHeight: 45).contentShape(Rectangle())
                                }.accessibilityIdentifier("activity.event.\(event.id).accounts")
                            }.font(.footnote).buttonStyle(.plain).foregroundStyle(Color("Accent"))
                        }
                        .id(event.id)
                        .listRowInsets(rowInsets)
                        .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
                        .onAppear { eventAppeared(event, events: events) }
                    } else {
                        eventButton(snapshot, event)
                            .id(event.id)
                            .listRowInsets(rowInsets)
                            .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
                            .onAppear { eventAppeared(event, events: events) }
                    }
                }
                if events.isEmpty && store.activity.hasMore {
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                        .task(id: store.activity.events.last?.id) { await store.loadOlderActivity() }
                }
                if store.activityLoadingMore {
                    Text("さらに前の出来事を読み込んでいます").font(.footnote).foregroundStyle(.secondary)
                } else if store.activity.hasMore {
                    Button("さらに前の会話を見る") { Task { await store.loadOlderActivity() } }
                        .accessibilityIdentifier("activity.older")
                }
                if let error = store.activityError { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }
        } header: { ActivityHeading(title: "直近の出来事", count: events.count) }
    }

    private func openEvent(_ event: ActivityEvent, talk: ConversationSeat? = nil) {
        let current = store.conversationSnapshot()
        guard let seat = selection.select(event, in: current, chooseMember: talk == nil) else { return }
        // Never redirect a named action to a different seat after a refresh.
        if let talk, seat.id != talk.id || Destination.tab(seat.tab) != Destination.tab(talk.tab) {
            selection.unavailable = true
            return
        }
        open(seat)
    }

    private func eventButton(_ snapshot: ConversationSnapshot, _ event: ActivityEvent,
                             talk: ConversationSeat? = nil) -> some View {
        let available = event.tabIds.filter { snapshot.eventDestination($0) != nil }
        let action = talk.map { "「\($0.name)」を開く" }
        return Button {
            openEvent(event, talk: talk)
        } label: {
            let parent = snapshot.eventParent(event)
            let seat = snapshot.singleEventSeat(event)
            ActivityRowLabel(seat: seat, name: parent == nil ? snapshot.eventName(event) : seat?.name ?? "",
                time: ActivityTime.timestamp(event.at, now: snapshot.now),
                status: Text(event.kindLabel).font(.caption2.weight(.semibold))
                    .foregroundStyle(event.kind == "start" ? Color.green : event.kind == "limit" || event.kind == "question" ? .orange : .secondary),
                preview: event.text, previewLimit: 2, parent: parent?.name, action: action)
        }.buttonStyle(.plain)
            .disabled(available.isEmpty)
            .accessibilityLabel((action.map { $0 + "、" } ?? "") + eventLabel(snapshot, event))
            .accessibilityHint(available.isEmpty ? "この席は開けません" : "")
            .accessibilityIdentifier("activity.event.\(event.id)")
            // A group can shrink under the same event ID. Recreate its menu when the members change.
            .id(event.tabIds)
            .contextMenu {
                if let seat = snapshot.singleEventSeat(event) {
                    SeatCloseMenuItem(store: store, seat: seat, source: .activity)
                }
            }
            .activityRowGeometry()
    }
    private func eventAppeared(_ event: ActivityEvent, events: [ActivityEvent]) {
        markContent(true)
        if event.id == events.last?.id { Task { await store.loadOlderActivity() } }
    }

    private func movingLabel(_ snapshot: ConversationSnapshot, _ seat: ConversationSeat) -> String {
        ["作業中", seat.name, AppIdentity.name(SessionPreview.agentMark(seat.tab)),
         AppIdentity.metadata(for: seat.tab), countLabel(snapshot, seat)].filter { !$0.isEmpty }.joined(separator: "、")
    }
    private func attentionLabel(_ snapshot: ConversationSnapshot, _ seat: ConversationSeat) -> String {
        [seat.name, AppIdentity.name(SessionPreview.agentMark(seat.tab)), AppIdentity.metadata(for: seat.tab),
         seat.attentionLabel, ActivityTime.timestamp(seat.endedAt, now: snapshot.now), SessionPreview.mask(seat.question)]
            .filter { !$0.isEmpty }.joined(separator: "、")
    }
    private func eventLabel(_ snapshot: ConversationSnapshot, _ event: ActivityEvent) -> String {
        let seat = snapshot.singleEventSeat(event)
        return [ActivityTime.timestamp(event.at, now: snapshot.now), snapshot.eventName(event),
                seat.map { AppIdentity.name(SessionPreview.agentMark($0.tab)) } ?? "",
                AppIdentity.metadata(for: seat?.tab), event.kindLabel, SessionPreview.mask(event.text)]
            .filter { !$0.isEmpty }.joined(separator: "、")
    }
    private func countLabel(_ snapshot: ConversationSnapshot, _ seat: ConversationSeat) -> String {
        let count = snapshot.workingChildren(seat).count
        return count == 0 ? "" : "作業中の子 \(count) 席"
    }
    private func markContent(_ visible: Bool) {
        guard visible else { return }
        contentVisible = true
        PocketMetrics.activityRowAppeared(cached: store.overviewFromCache)
    }
    private func open(_ seat: ConversationSeat) {
        guard let destination = Destination.tab(seat.tab) else { return }
        let tappedAt = PocketMetrics.now
        // The seat counts as seen only if the push really happened, so a
        // delayed push that is dropped (machine switched, path changed) leaves
        // it unseen. `navigate` appends synchronously, so the path shows it.
        func push() {
            let depth = store.navigationPath.count
            navigate(destination)
            guard store.navigationPath.count == depth + 1, store.navigationPath.last == destination else { return }
            store.situation.markSeen(seat.entry)
        }
        guard case .talk = destination else {
            push()
            return
        }
        let base = store.base
        let path = store.navigationPath
        // Let the row's touch reach a display turn before starting the
        // native push. Keep measuring from the original tap.
        Task { @MainActor in
            await TalkDisplayTurn.wait()
            guard store.base == base, store.navigationPath == path else { return }
            TalkOpen.tapped(at: tappedAt)
            push()
        }
    }
}

struct ConversationsView: View {
    @Bindable var store: PocketStore
    @Binding var revealedTabID: String?
    let navigate: (Destination) -> Void
    @Binding var query: String
    @Binding var folder: ConversationFolder
    @Environment(\.scenePhase) private var scenePhase
    @State private var listVisible = false
    @State private var clock = Date()
    @State private var highlighted: String?
    @State private var revealedSeat: String?
    @State private var receivedRevealID: String?

    var body: some View {
        let snapshot = store.conversationSnapshot(at: clock)
        let seats = snapshot.ordered(folder, pinned: Set(store.situation.pinned), query: query)
        ScrollViewReader { proxy in
            List {
                ConversationSearchField(query: $query).frame(minHeight: 52)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)).listRowSeparator(.hidden)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ConversationFolder.allCases) { item in
                            Button { folder = item } label: {
                                Text("\(item.title) \(snapshot.count(item))").font(.subheadline)
                                    .fontWeight(folder == item ? .semibold : .regular)
                                    .padding(.horizontal, 11).padding(.vertical, 7)
                                    .background(folder == item ? Color(uiColor: .tertiarySystemFill) : Color(uiColor: .secondarySystemFill), in: Capsule())
                            }.buttonStyle(.plain).accessibilityIdentifier("conversation.folder.\(item.rawValue)")
                                .accessibilityAddTraits(folder == item ? [.isSelected] : [])
                        }
                    }
                }.listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
                Button { navigate(.background) } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "archivebox").font(.title2).foregroundStyle(.secondary)
                            .frame(width: 46, height: 46).background(.quaternary, in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text("裏で動く席").font(.headline)
                            Text("子の作業席とジョブ \(snapshot.background.count) 席 · 作業中 \(snapshot.backgroundWorkingCount)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("conversation.background")
                Button { navigate(.hermes) } label: {
                    HStack(spacing: 11) {
                        HermesMark()
                        VStack(alignment: .leading, spacing: 3) {
                            Text(HermesLook.name).font(.headline)
                            Text("Slack の DM と同じ会話").font(.footnote).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("open.hermes")
                if store.overview == nil && store.overviewError == nil { ActivitySkeleton() }
                ForEach(seats) { seat in
                    ConversationRow(store: store, seat: seat, snapshot: snapshot, navigate: navigate)
                        .accessibilityValue(revealedSeat != nil && seat.tab.tabId == revealedSeat ? "新しい席" : "")
                        .id(seat.id)
                        .listRowBackground(seat.tab.tabId == highlighted ? Color.accentColor.opacity(0.14) : Color(uiColor: .systemBackground))
                        .onAppear { PocketMetrics.situationRowAppeared(cached: store.overviewFromCache) }
                }
            }.listStyle(.plain).accessibilityIdentifier("situation.list")
                .modifier(PocketPullRefresh(motion: store.motion) { await store.refreshOverview() })
                .onScrollPhaseChange { _, phase in store.setListInteracting(phase != .idle, at: clock) }
                .onAppear {
                    listVisible = true
                    receivedRevealID = revealedTabID
                    reveal(proxy, snapshot: snapshot)
                    PocketMetrics.situationVisibility(true, screen: "search")
                }
                .onDisappear {
                    listVisible = false; store.setListInteracting(false)
                    revealedSeat = nil; highlighted = nil
                    if ConversationRevealRules.shouldClear(received: receivedRevealID, pending: revealedTabID) { revealedTabID = nil }
                    receivedRevealID = nil
                    PocketMetrics.situationVisibility(false, screen: "search")
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await Task.yield()
                    if !Task.isCancelled && listVisible && !seats.isEmpty {
                        PocketMetrics.situationRowAppeared(cached: store.overviewFromCache)
                    }
                }
                .onChange(of: revealedTabID, initial: true) { _, id in
                    guard listVisible, let id else { return }
                    receivedRevealID = id
                    reveal(proxy, snapshot: snapshot)
                }
                .onChange(of: seats.map(\.id)) { _, _ in reveal(proxy, snapshot: snapshot) }
                .task {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                        clock = .now
                    }
                }
        }
        .navigationTitle(Destination.search.title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) { ConnectionBanner(store: store) }
        .winConnectionBand()
        .modifier(SeatRoleErrorToast(store: store, bottomPadding: 12))
        .modifier(SeatClosePresentation(store: store, source: .search))
    }
    private func reveal(_ proxy: ScrollViewProxy, snapshot: ConversationSnapshot) {
        guard let id = revealedTabID, let seat = snapshot.byTab[id], seat.role == .talk else { return }
        revealedTabID = nil; highlighted = id; revealedSeat = id
        proxy.scrollTo(seat.id, anchor: .center)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if highlighted == id { highlighted = nil }
        }
    }
}

private struct ConversationRow: View {
    @Bindable var store: PocketStore
    let seat: ConversationSeat
    let snapshot: ConversationSnapshot
    let navigate: (Destination) -> Void
    var closeSource: SeatCloseSource = .search
    private var waitingToSend: String? {
        guard case .talk(let id)? = Destination.tab(seat.tab),
              let room = LaunchTalks.shared.room(sessionID: id, base: store.base),
              room.record.result?.tabId == seat.tab.tabId, room.waitingFollowUpCount > 0 else { return nil }
        return room.recoveryStatus
    }
    private var unseen: Bool { store.situation.unseen(seat.entry, group: seat.working ? .working : .awake) }
    private var spokenLabel: String {
        let status = seat.working ? "作業中 " + ActivityTime.elapsed(from: seat.startedAt, now: snapshot.now)
            : seat.needsAction ? seat.attentionLabel + " " + SessionPreview.mask(seat.question)
            : SessionPreview.text(tab: seat.tab, lines: store.lines, workspace: seat.entry.workspaceName)
        let mark = SessionPreview.agentMark(seat.tab)
        let agent = AppIdentity.name(mark)
        var parts = [agent, AppIdentity.metadata(for: seat.tab), seat.name, ActivityTime.timestamp(seat.lastAt, now: snapshot.now), status]
        if seat.working { parts.append(SessionPreview.text(tab: seat.tab, lines: store.lines, workspace: seat.entry.workspaceName)) }
        if !seat.childIDs.isEmpty {
            let children = snapshot.workingChildren(seat)
            parts.append("子 \(seat.childIDs.count) 席、作業中 \(children.count)")
            let waiting = snapshot.attentionChildren(seat).count
            if waiting > 0 { parts.append("返事待ち \(waiting)") }
            if let longest = children.compactMap(\.startedAt).min() { parts.append("最長 " + ActivityTime.elapsed(from: longest, now: snapshot.now)) }
        }
        if let waitingToSend { parts.append(waitingToSend) }
        if store.situation.isPinned(seat.id) { parts.append("上に固定") }
        if unseen { parts.append("未読") }
        return parts.filter { !$0.isEmpty }.joined(separator: "、")
    }
    var body: some View {
        Button {
            guard let destination = Destination.tab(seat.tab) else { return }
            TalkOpen.tapped(); store.situation.markSeen(seat.entry); navigate(destination)
        } label: {
            HStack(alignment: .top, spacing: 11) {
                SeatAvatar(seat: seat, size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        if store.situation.isPinned(seat.id) { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                        Text(seat.name).font(.headline).lineLimit(1)
                        Spacer(minLength: 3)
                        Text(ActivityTime.timestamp(seat.lastAt, now: snapshot.now)).font(.caption).foregroundStyle(.secondary)
                    }
                    AppIdentityLine(tab: seat.tab)
                    if let waitingToSend {
                        Text(waitingToSend).font(.caption).foregroundStyle(.secondary)
                    }
                    if seat.working {
                        Text("作業中… \(ActivityTime.elapsed(from: seat.startedAt, now: snapshot.now))")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
                        Text(SessionPreview.text(tab: seat.tab, lines: store.lines, workspace: seat.entry.workspaceName))
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    } else if seat.needsAction {
                        HStack(alignment: .top, spacing: 5) {
                            Text(seat.attentionLabel).font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                                .fixedSize()
                            Text(SessionPreview.mask(seat.question)).font(.subheadline)
                                .foregroundStyle(.secondary).lineLimit(2)
                        }
                    } else {
                        Text(SessionPreview.text(tab: seat.tab, lines: store.lines, workspace: seat.entry.workspaceName))
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if !seat.childIDs.isEmpty {
                        let children = snapshot.workingChildren(seat)
                        let longest = children.compactMap(\.startedAt).min()
                        let waiting = snapshot.attentionChildren(seat).count
                        Text("子 \(seat.childIDs.count) 席 · 作業中 \(children.count)" +
                             (waiting > 0 ? " · 返事待ち \(waiting)" : "") +
                             (children.isEmpty ? "" : " · 最長 \(ActivityTime.elapsed(from: longest, now: snapshot.now))"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if seat.needsAttention {
                    Text("!").font(.caption.weight(.heavy)).foregroundStyle(.black)
                        .frame(width: 21, height: 21).background(.orange, in: Circle())
                        .accessibilityLabel("返事待ち")
                } else if unseen { Circle().fill(Color("Accent")).frame(width: 7, height: 7).accessibilityLabel("未読") }
            }.padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).accessibilityHidden(true)
        }.buttonStyle(.plain).accessibilityLabel(spokenLabel)
            .accessibilityHint("会話を開く").accessibilityIdentifier("situation.row.\(seat.id)")
            .swipeActions(edge: .trailing, allowsFullSwipe: SeatCloseTarget(seat) != nil) {
                if SeatCloseTarget(seat) != nil {
                    Button { store.requestSeatClose(seat, source: closeSource) } label: {
                        Label("閉じる", systemImage: "xmark")
                    }.tint(.red).accessibilityIdentifier("seat.close.\(seat.id)")
                }
                Button { store.situation.togglePin(seat.id) } label: {
                    Label(store.situation.isPinned(seat.id) ? "ピンを外す" : "上に固定", systemImage: "pin")
                }.tint(Color("Accent"))
                if unseen {
                    Button { store.situation.markSeen(seat.entry) } label: { Label("読んだ", systemImage: "checkmark.circle") }.tint(.gray)
                }
                Button { store.moveSeat(seat.tab, to: seat.role == .talk ? .work : .talk) } label: {
                    Label(seat.role == .talk ? "裏へ" : "会話へ", systemImage: "archivebox")
                }.tint(.indigo)
            }
            .contextMenu {
                Button(store.situation.isPinned(seat.id) ? "ピンを外す" : "上に固定", systemImage: "pin") { store.situation.togglePin(seat.id) }
                if unseen { Button("読んだ", systemImage: "checkmark.circle") { store.situation.markSeen(seat.entry) } }
                Button(seat.role == .talk ? "裏へ" : "会話へ", systemImage: "archivebox") {
                    store.moveSeat(seat.tab, to: seat.role == .talk ? .work : .talk)
                }
                SeatCloseMenuItem(store: store, seat: seat, source: closeSource, separated: true)
            }
    }
}

struct BackgroundSeatsView: View {
    @Bindable var store: PocketStore
    let navigate: (Destination) -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let snapshot = store.conversationSnapshot(at: context.date)
            let groups = Dictionary(grouping: snapshot.background) { $0.rootID ?? $0.tab.tabId ?? $0.id }
            List {
                ForEach(groups.keys.sorted(), id: \.self) { root in
                    Section {
                        ForEach(groups[root] ?? []) { seat in
                            ConversationRow(store: store, seat: seat, snapshot: snapshot, navigate: navigate, closeSource: .background)
                        }
                    } header: { Text(snapshot.byTab[root]?.name ?? "独立した席") }
                }
            }.listStyle(.insetGrouped).navigationTitle("裏で動く席")
                .accessibilityIdentifier("conversation.background.list")
                .onScrollPhaseChange { _, phase in store.setListInteracting(phase != .idle, at: context.date) }
                .onDisappear { store.setListInteracting(false) }.winConnectionBand()
        }
        .modifier(SeatClosePresentation(store: store, source: .background))
    }
}

struct ConversationTalkHeader: View {
    @Bindable var pocket: PocketStore
    let sessionID: String
    var suppressWorking = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let snapshot = pocket.conversationSnapshot(at: context.date)
            if let seat = snapshot.seats.first(where: { Destination.tab($0.tab) == .talk(sessionID) }) {
                VStack(alignment: .leading, spacing: 5) {
                    if seat.working && !suppressWorking {
                        Text("作業中… \(ActivityTime.elapsed(from: seat.startedAt, now: snapshot.now))")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.green)
                            .accessibilityIdentifier("talk.activity.working")
                    }
                    if !seat.childIDs.isEmpty {
                        let waiting = snapshot.attentionChildren(seat).count
                        Text("子の席 \(seat.childIDs.count) · 作業中 \(snapshot.workingChildren(seat).count)" +
                             (waiting > 0 ? " · 返事待ち \(waiting)" : ""))
                            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("talk.activity.children.count")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 7) {
                                ForEach(snapshot.orderedChildren(seat)) { child in
                                    Button {
                                        guard let destination = Destination.tab(child.tab) else { return }
                                        TalkOpen.tapped(); pocket.navigationPath.append(destination)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Circle().fill(child.working ? .green : child.needsAttention ? .orange : .gray).frame(width: 7, height: 7)
                                            Text(child.name).lineLimit(1).frame(maxWidth: 150)
                                            Text(child.working
                                                 ? ActivityTime.elapsed(from: child.startedAt, now: snapshot.now)
                                                 : DrawerSeatState.label(child))
                                                .foregroundStyle(child.working ? .green : .secondary)
                                        }.font(.caption).padding(.horizontal, 9).padding(.vertical, 7)
                                            .background(.quaternary, in: Capsule()).accessibilityHidden(true)
                                    }.buttonStyle(.plain)
                                        .accessibilityLabel(child.name + "、" + DrawerSeatState.label(child))
                                        .accessibilityIdentifier("talk.activity.child.\(child.id)")
                                }
                            }
                        }.accessibilityIdentifier("talk.activity.children")
                    }
                }.padding(.horizontal, 14).padding(.vertical, (seat.working && !suppressWorking) || !seat.childIDs.isEmpty ? 7 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemBackground))
            }
        }
    }
}
