import SwiftUI
import UIKit

struct DrawerView: View {
    @Bindable var store: PocketStore
    let close: () -> Void
    let navigate: (Destination) -> Void
    @State private var panel: DrawerPanelState
    @State private var scrolling = false
    @State private var clock = Date()
    private struct Listing {
        let model: DrawerSnapshot
        let results: [DrawerSearchResult]?
        let error: String?
    }
    @State private var frozen: Listing?
    private enum Exposure { case hidden, partial, open }
    private var scope: String { store.base + (TalkLaunch.argument("-PocketDrawerPreferenceScope") ?? "") }
    @State private var visible = false
    @State private var presented = false
    @GestureState private var touching = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .subheadline) private var searchHeight: CGFloat = 44

    init(store: PocketStore, close: @escaping () -> Void, navigate: @escaping (Destination) -> Void) {
        self.store = store
        self.close = close
        self.navigate = navigate
        // UI tests use an isolated namespace, without changing production defaults.
        let scope = store.base + (TalkLaunch.argument("-PocketDrawerPreferenceScope") ?? "")
        _panel = State(initialValue: DrawerPanelState(scope: scope))
    }

    var body: some View {
        // Keep the same ScrollView mounted offscreen without reading live lists or filtering.
        let listing = panel.snapshot(visible: visible && panel.scope == scope) {
            DrawerSnapshot(store.overview, snapshot: store.conversationSnapshot(at: clock))
        }.map { model in
            let searching = !panel.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return Listing(model: model, results: searching ? model.search(panel.query) : nil, error: store.overviewError)
        } ?? frozen
        ZStack {
            if panel.scope == scope, let listing {
                contents(listing)
            } else {
                Color.clear
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drawer.panel")
        .accessibilityHidden(!presented)
        .onGeometryChange(for: Exposure.self) { geometry in
            let edge = geometry.frame(in: .global).maxX
            return edge <= 0.5 ? .hidden : edge >= geometry.size.width - 0.5 ? .open : .partial
        } action: { exposure in
            if visible && exposure == .hidden && panel.scope == scope { frozen = listing }
            if !visible && exposure != .hidden { clock = Date(); frozen = nil }
            visible = exposure != .hidden
            presented = exposure == .open
            if !presented { scrolling = false; store.setListInteracting(false) }
        }
        .task(id: visible) {
            guard visible else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                clock = Date()
            }
        }
        .onChange(of: scope) { _, next in frozen = nil; panel.changeScope(next) }
        .onDisappear { store.setListInteracting(false) }
        .modifier(SeatClosePresentation(store: store, source: .drawer, isVisible: presented))
    }

    private func contents(_ listing: Listing) -> some View {
        let model = listing.model
        return VStack(spacing: 0) {
            top
            shortcuts
            ScrollView {
                LazyVStack(spacing: 10) {
                    if listing.results == nil {
                        ForEach(model.workspaces) { workspace in workspaceSection(workspace) }
                        if model.workspaces.isEmpty {
                            Text("席の一覧はまだありません").font(.footnote).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                    } else if let results = listing.results {
                        ForEach(results) { result in
                            seatRow(result.seat, workspaceName: result.workspaceName,
                                    identifier: "drawer.search.seat.\(result.id)")
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                        }
                        if results.isEmpty {
                            Text("見つかりませんでした").font(.footnote).foregroundStyle(.secondary).padding()
                                .accessibilityIdentifier("drawer.search.empty")
                        }
                    }
                    if let error = listing.error {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 16)
            }
            .accessibilityIdentifier("drawer.list")
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in
                scrolling = phase != .idle
                store.setListInteracting(scrolling || touching)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($touching) { _, value, _ in value = true })
            .onChange(of: touching) { _, value in store.setListInteracting(value || scrolling) }
        }
    }

    private var top: some View {
        HStack(spacing: 6) {
            HStack(spacing: 7) {
                if presented {
                    DrawerSearchField(query: $panel.query, accessible: true).frame(height: searchHeight)
                } else {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass")
                        Text(panel.query.isEmpty ? "席を探す" : panel.query).lineLimit(1)
                        Spacer(minLength: 0)
                    }.foregroundStyle(.secondary).padding(.horizontal, 11)
                        .frame(height: searchHeight).accessibilityHidden(true)
                }
                if !panel.query.isEmpty {
                    Button { panel.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 28, height: 32)
                    }.buttonStyle(.plain).accessibilityLabel("検索を消す")
                        .accessibilityIdentifier("drawer.search.clear")
                }
            }.font(.subheadline).padding(.horizontal, 3).frame(minHeight: 36)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            Button {
                dismissSearch()
                store.setListInteracting(false)
                close()
            } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 30, height: 30)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("引き出しを閉じる")
                .accessibilityIdentifier("drawer.close")
        }.padding(.leading, 12).padding(.trailing, 4).padding(.top, 4)
    }

    private var shortcuts: some View {
        HStack(spacing: 0) {
            shortcut("成果物", symbol: "doc.text", destination: .hub, id: "hub")
            shortcut("ファイル", symbol: "folder", destination: .files, id: "files")
            // The harness's own face, the one its list and its rooms wear, so the way
            // in is recognisably the same assistant (2026-10-25).
            shortcut("ハーネス", symbol: "person", face: HermesLook.avatar, destination: .hermes, id: "hermes")
            shortcut("設定", symbol: "gearshape", destination: .settings, id: "settings")
        }.padding(.horizontal, 8).padding(.bottom, 5)
    }

    private func shortcut(_ title: String, symbol: String, face: String? = nil, destination: Destination, id: String) -> some View {
        Button { open(destination) } label: {
            VStack(spacing: 4) {
                // The symbol stays as the fallback should the image set ever be missing.
                if let face, UIImage(named: face) != nil {
                    // The drawing's ink alone, in the row's own colour: no plate, and
                    // not the portrait's paper either (240/255 grey, which read as a
                    // tile on the drawer and as a white block on dark). The paper is
                    // lifted to white and the ink becomes the mask, so the face has a
                    // line symbol's weight and colour beside the other three. 22 pt is
                    // the height an 18 pt symbol's line occupies, so the four labels
                    // stay on one baseline.
                    Color("Accent")
                        .frame(width: 22, height: 22)
                        .mask {
                            Image(face).resizable().interpolation(.high).scaledToFill()
                                .frame(width: 22, height: 22)
                                .grayscale(1).brightness(0.08)
                                .colorInvert().luminanceToAlpha()
                        }
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: symbol).font(.system(size: 18))
                }
                Text(title).font(.caption2).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.8).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity, minHeight: 54).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Color("Accent"))
            .accessibilityLabel(title).accessibilityIdentifier("drawer.shortcut.\(id)")
    }

    private func workspaceSection(_ workspace: DrawerWorkspace) -> some View {
        let collapsed = panel.disclosure.isCollapsed(workspace.id)
        return VStack(spacing: 0) {
            Button {
                withAnimation(store.motion.rowAnimation) { panel.disclosure.toggleWorkspace(workspace.id) }
            } label: {
                Group {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(workspace.name).font(.subheadline.weight(.semibold))
                            headingBadges(workspace, collapsed: collapsed)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(spacing: 6) {
                            Text(workspace.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            headingBadges(workspace, collapsed: collapsed)
                        }
                    }
                }.padding(.horizontal, 12).padding(.vertical, 9).frame(minHeight: 44)
                    .contentShape(Rectangle()).accessibilityHidden(true)
            }.buttonStyle(.plain)
                .accessibilityLabel(([workspace.name] + workspace.headingLabels).joined(separator: "、"))
                .accessibilityValue(collapsed ? "閉じています" : "開いています")
                .accessibilityHint("席の一覧を開く・たたむ")
                .accessibilityIdentifier("drawer.workspace.\(workspace.id)")
            if !collapsed {
                ForEach(workspace.roots) { root in
                    seatRow(root.seat)
                    if !root.children.isEmpty {
                        let expanded = panel.disclosure.isExpanded(root.disclosureID, workspace: workspace.id)
                        Button {
                            withAnimation(store.motion.rowAnimation) {
                                panel.disclosure.toggleRoot(root.disclosureID, workspace: workspace.id)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Circle().fill(root.children.contains(where: \.working) ? workingColor : Color.secondary)
                                    .frame(width: 5, height: 5)
                                Text(root.childSummary).font(.caption2).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                            }.padding(.leading, 54).padding(.trailing, 13).frame(minHeight: 36)
                                .contentShape(Rectangle()).accessibilityHidden(true)
                        }.buttonStyle(.plain)
                            .accessibilityLabel(root.seat.name + "、" + root.childSummary)
                            .accessibilityValue(expanded ? "開いています" : "閉じています")
                            .accessibilityHint("子の席を開く・たたむ")
                            .accessibilityIdentifier("drawer.children.\(root.id)")
                        if expanded {
                            VStack(spacing: 0) {
                                ForEach(root.children) { child in seatRow(child, child: true) }
                            }.padding(.leading, 22)
                                .overlay(alignment: .leading) {
                                    Rectangle().fill(Color(uiColor: .separator).opacity(0.45))
                                        .frame(width: 2).padding(.leading, 26)
                                }
                        }
                    }
                }
                if !workspace.files.isEmpty { filesRow(workspace) }
                if let error = workspace.error {
                    Text(error).font(.footnote).foregroundStyle(.secondary).padding(12)
                }
            }
        }.padding(.bottom, collapsed ? 0 : 5)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func headingBadges(_ workspace: DrawerWorkspace, collapsed: Bool) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 5))
        return layout {
            if workspace.workingCount > 0 { badge("作業中 \(workspace.workingCount)", color: workingColor) }
            if workspace.attentionCount > 0 { badge("返事待ち \(workspace.attentionCount)", color: attentionColor) }
            if workspace.reviewCount > 0 { badge("要確認 \(workspace.reviewCount)", color: .secondary) }
            if workspace.workingCount == 0 && workspace.attentionCount == 0 && workspace.reviewCount == 0 { badge("動きなし", color: .secondary) }
            Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
    }

    private var workingColor: Color {
        colorScheme == .dark ? .green : Color(red: 0.08, green: 0.48, blue: 0.23)
    }
    private var attentionColor: Color {
        colorScheme == .dark ? .orange : Color(red: 0.70, green: 0.33, blue: 0.04)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2).background(color.opacity(0.13), in: Capsule())
            .fixedSize()
    }

    private func seatRow(_ seat: ConversationSeat, child: Bool = false, workspaceName: String? = nil,
                         identifier: String? = nil) -> some View {
        let destination = Destination.tab(seat.tab)
        return Button { if let destination { open(destination, seat: seat) } } label: {
            HStack(alignment: .top, spacing: 9) {
                SeatAvatar(seat: seat, size: child ? 26 : 30).padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    if typeSize.isAccessibilitySize {
                        Text(seat.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                        seatStatus(seat)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(seat.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            seatStatus(seat).fixedSize()
                        }
                    }
                    AppIdentityLine(tab: seat.tab)
                    if seat.needsAction && !seat.question.isEmpty {
                        Text(SessionPreview.mask(seat.question)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let workspaceName {
                        Text(workspaceName).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }.padding(.horizontal, 12).padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle()).accessibilityHidden(true)
        }.buttonStyle(.plain).disabled(destination == nil)
            .accessibilityLabel(([seat.name, agentName(seat), AppIdentity.metadata(for: seat.tab), DrawerSeatState.label(seat)]
                + (seat.needsAction ? [SessionPreview.mask(seat.question)] : [])
                + [workspaceName ?? ""]).filter { !$0.isEmpty }.joined(separator: "、"))
            .accessibilityIdentifier(identifier ?? "drawer.seat.\(seat.id)")
            .contextMenu { SeatCloseMenuItem(store: store, seat: seat, source: .drawer) }
    }

    @ViewBuilder private func seatStatus(_ seat: ConversationSeat) -> some View {
        if seat.needsAttention {
            Text("返事待ち").font(.caption2.weight(.semibold)).foregroundStyle(.black)
                .padding(.horizontal, 6).padding(.vertical, 2).background(Color.orange, in: Capsule())
        } else {
            Text(DrawerSeatState.label(seat)).font(.caption2)
                .foregroundStyle(seat.working ? workingColor : Color.secondary)
        }
    }

    private func filesRow(_ workspace: DrawerWorkspace) -> some View {
        let expanded = panel.expandedFiles.contains(workspace.id)
        return VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.horizontal, 12)
            Button {
                withAnimation(store.motion.rowAnimation) {
                    if expanded { panel.expandedFiles.remove(workspace.id) } else { panel.expandedFiles.insert(workspace.id) }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "doc.text")
                    Text(workspace.filesLabel).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).frame(minHeight: 44)
                    .contentShape(Rectangle()).accessibilityHidden(true)
            }.buttonStyle(.plain).accessibilityLabel(workspace.filesLabel)
                .accessibilityValue(expanded ? "開いています" : "閉じています")
                .accessibilityIdentifier("drawer.files.\(workspace.id)")
            if expanded {
                ForEach(workspace.files) { file in
                    Text(file.name).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 20).padding(.vertical, 7)
                        .accessibilityIdentifier("drawer.file.\(file.id)")
                }
            }
        }
    }

    private func agentName(_ seat: ConversationSeat) -> String {
        AppIdentity.name(SessionPreview.agentMark(seat.tab))
    }

    private func dismissSearch() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func open(_ destination: Destination, seat: ConversationSeat? = nil) {
        dismissSearch()
        store.setListInteracting(false)
        let base = store.base
        navigate(destination)
        // The drawer replaces the root path synchronously rather than pushing onto it.
        guard let seat, store.base == base, store.navigationPath == [destination],
              Destination.tab(seat.tab) == destination else { return }
        store.situation.markSeen(seat.entry)
    }
}

private struct DrawerSearchField: UIViewRepresentable {
    @Binding var query: String
    let accessible: Bool
    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }
    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = "席を探す"
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        bar.accessibilityElementsHidden = !accessible
        bar.searchTextField.font = .preferredFont(forTextStyle: .subheadline)
        bar.searchTextField.adjustsFontForContentSizeCategory = true
        bar.searchTextField.clearButtonMode = .never
        bar.searchTextField.backgroundColor = .clear
        bar.searchTextField.accessibilityIdentifier = "drawer.search"
        bar.searchTextField.accessibilityLabel = "席を探す"
        return bar
    }
    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.query = $query
        bar.accessibilityElementsHidden = !accessible
        if bar.text != query { bar.text = query }
    }
    @MainActor final class Coordinator: NSObject, UISearchBarDelegate {
        var query: Binding<String>
        init(query: Binding<String>) { self.query = query }
        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) { query.wrappedValue = searchText }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.searchTextField.resignFirstResponder() }
    }
}
