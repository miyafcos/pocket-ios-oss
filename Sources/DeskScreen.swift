import SwiftUI
import UIKit

/// The compact desktop uses the original point sizes at the standard setting.
struct DeskSizing: DynamicProperty {
    @ScaledMetric(relativeTo: .body) private var reference: CGFloat = 17
    private var scale: CGFloat { max(1, reference / 17) }
    func font(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: size * scale, weight: weight, design: design)
    }
    var bar: CGFloat { 30 + (scale - 1) * 16 }
}

struct DeskScreen: View {
    var sizing = DeskSizing()
    let presentation: DeskPresentation
    let dismiss: @MainActor () -> Void
    let scenePhase: ScenePhase
    @State private var now = Date()
    private var model: DeskModel { presentation.model }
    private var orientation: DeskOrientation { presentation.orientation }
    private var pollKey: String { "\(scenePhase == .active):\(orientation.ready):\(model.requestKey)" }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                workspaceBar
                if model.unsupported {
                    VStack(spacing: 8) {
                        Text("未対応").font(.headline)
                        Text("サーバーの更新待ち").font(.subheadline)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("desk.unsupported")
                } else if model.zoomPane != nil {
                    zoom
                } else if let workspace = model.workspace {
                    grid(workspace).id(workspace.id)
                } else {
                    Text(model.failures > 0 ? "PC の画面を取得できません · 不明" : "PC の画面を読み込み中")
                        .font(sizing.font(11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if !orientation.ready {
                Color.black.ignoresSafeArea()
                if orientation.rotationError && !orientation.closing {
                    Button("閉じる") { close() }.accessibilityIdentifier("desk.rotationClose")
                }
            }
        }
        .background(Color.black)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .ignoresSafeArea(.container, edges: .bottom)
        .simultaneousGesture(TapGesture().onEnded { orientation.interacted() })
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in orientation.interacted() })
        .task(id: pollKey) {
            guard scenePhase == .active, orientation.ready, !model.closed else { return }
            await model.run()
        }
        .task(id: scenePhase) {
            orientation.updateIdle(active: scenePhase == .active, now: Date())
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                now = Date()
                orientation.updateIdle(active: true, now: now)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in model.sceneChanged(active: phase == .active) }
        .overlay(alignment: .bottomLeading) {
            if DeskStubFixture.active, TalkLaunch.argument("-PocketDeskProbe") == "YES" {
                Text(DeskStubFixture.probe + " bold=\(UIAccessibility.isBoldTextEnabled)").font(.system(size: 8)).accessibilityIdentifier("desk.debug")
            }
        }
        .onDisappear { orientation.restore() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desk.screen")
    }

    private var workspaceBar: some View {
        HStack(spacing: 5) {
            Button { close() } label: {
                Image(systemName: "xmark").font(sizing.font(12, weight: .semibold))
                    .frame(width: sizing.bar, height: sizing.bar).contentShape(Rectangle())
            }.accessibilityLabel("PC の画面を閉じる").accessibilityIdentifier("desk.close")
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(Array((model.payload?.workspaces ?? []).enumerated()), id: \.element.id) { entry in
                        DeskWorkspaceChip(workspace: entry.element, index: entry.offset,
                                          selected: model.workspace?.id == entry.element.id) {
                            orientation.interacted(); model.selectWorkspace(entry.element.id)
                        }
                    }
                }
            }.scrollIndicators(.hidden)
                .onScrollPhaseChange { _, phase in if phase != .idle { orientation.interacted() } }
            if model.payload?.screenKind == "lines" {
                Text("簡易表示").font(sizing.font(9)).foregroundStyle(.orange).accessibilityIdentifier("desk.simple")
            }
            if orientation.rotationError {
                Text("回転できません").font(sizing.font(9)).accessibilityIdentifier("desk.orientationError")
            }
            Text(updatedTime).font(sizing.font(9, design: .monospaced)).fixedSize().foregroundStyle(.gray)
                .accessibilityLabel(model.lastSuccess == nil ? "未更新" : "最終更新 " + updatedTime)
                .accessibilityIdentifier("desk.updated")
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4).frame(height: sizing.bar)
        .background(Color(white: 0.10))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(white: 0.23)).frame(height: 1) }
    }
    private var updatedTime: String {
        guard let date = model.lastSuccess else { return "--:--:--" }
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    private func grid(_ workspace: DeskWorkspace) -> some View {
        GeometryReader { geometry in
            let frames = DeskLayout.frames(workspace, size: geometry.size)
            ZStack(alignment: .topLeading) {
                Color.deskBackground(workspace.panes.first?.screen?.theme)
                ForEach(frames) { frame in
                    DeskPaneTile(pane: frame.pane,
                                 index: workspace.panes.firstIndex { $0.id == frame.id } ?? 0,
                                 state: model.state(frame.pane.activeTab, at: now),
                                 now: model.serverNow(now), renderer: model.renderer, images: model.images) {
                        orientation.interacted(); model.openZoom(frame.pane)
                    }
                    .frame(width: frame.rect.width, height: frame.rect.height)
                    .position(x: frame.rect.midX, y: frame.rect.midY)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 35).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                orientation.interacted(); model.swipe(value.translation.width < 0 ? 1 : -1)
            })
        }.accessibilityElement(children: .contain).accessibilityIdentifier("desk.grid")
    }

    private var zoom: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { orientation.interacted(); model.closeZoom() } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .frame(width: sizing.bar, height: sizing.bar)
                        .frame(minWidth: 44, minHeight: 44, alignment: .top).contentShape(Rectangle())
                }
                .accessibilityLabel("拡大を閉じる").accessibilityIdentifier("desk.zoomClose")
                .frame(width: sizing.bar, height: sizing.bar, alignment: .top)
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(Array((model.zoomPane?.tabs ?? []).enumerated()), id: \.element.id) { index, tab in
                            Button { orientation.interacted(); model.selectZoomTab(tab) } label: {
                                HStack(spacing: 4) {
                                    if tab.isAntigravity { AppIdentityMark(mark: "AG", size: 13) }
                                    Text(SessionPreview.name(tab.row)).font(sizing.font(10, weight: .semibold))
                                }
                                    .padding(.horizontal, 8).frame(height: sizing.bar - 2).contentShape(Rectangle())
                                    .background(model.zoomTabID == tab.id ? Color.white.opacity(0.18) : .clear,
                                                in: RoundedRectangle(cornerRadius: 4))
                            }.accessibilityIdentifier("desk.zoomTab.\(index)")
                                .accessibilityLabel(tab.accessibleName)
                                .accessibilityAddTraits(model.zoomTabID == tab.id ? .isSelected : [])
                        }
                    }
                }.scrollIndicators(.hidden)
                .onScrollPhaseChange { _, phase in if phase != .idle { orientation.interacted() } }
                if let destination = model.zoomDestination {
                    Button("トークを開く") { close(to: destination) }
                        .font(sizing.font(11, weight: .semibold)).fixedSize()
                        .accessibilityIdentifier("desk.openTalk")
                }
            }.buttonStyle(.plain).frame(height: sizing.bar).background(Color(white: 0.10))
            DeskPaneHeading(tab: model.zoomTab, state: model.state(model.zoomTab, at: now),
                            now: model.serverNow(now), behind: 0)
            DeskZoomBody(screen: model.zoomScreen, tab: model.zoomTab, renderer: model.renderer, images: model.images,
                         onInteraction: { orientation.interacted() })
                .id(model.zoomTabID)
                .opacity(model.state(model.zoomTab, at: now).bodyOpacity)
        }.accessibilityElement(children: .contain).accessibilityIdentifier("desk.zoom")
    }
    private func close(to destination: Destination? = nil) { presentation.close(to: destination, dismiss: dismiss) }
}

private struct DeskWorkspaceChip: View {
    var sizing = DeskSizing()
    let workspace: DeskWorkspaceSummary
    let index: Int
    let selected: Bool
    let select: () -> Void
    private var spoken: String {
        let window = workspace.windowLabel.map { " · " + $0 } ?? ""
        let pc = workspace.pcActive ? " · PC 表示中" : ""
        return "\(workspace.name)\(window)\(pc) · 待ち \(workspace.waiting) · 動いている \(workspace.working)"
    }
    var body: some View {
        Button(action: select) {
            HStack(spacing: 4) {
                Text(workspace.name).lineLimit(1)
                if let window = workspace.windowLabel { Text(window).foregroundStyle(.gray) }
                if workspace.pcActive { Text("PC").foregroundStyle(.cyan) }
                if workspace.waiting > 0 { Text("待 \(workspace.waiting)").foregroundStyle(.orange) }
                if workspace.working > 0 { Text("動 \(workspace.working)").foregroundStyle(.green) }
            }
            .font(sizing.font(10, weight: .semibold))
            .padding(.horizontal, 7).frame(height: sizing.bar - 4).contentShape(Rectangle())
            .background(Color.white.opacity(selected ? 0.18 : 0.04), in: RoundedRectangle(cornerRadius: 4))
        }
        .accessibilityIdentifier("desk.workspace.\(index)")
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension DeskTab {
    var isAntigravity: Bool { SessionPreview.agentMark(row) == "AG" }
    var accessibleName: String {
        let name = SessionPreview.name(row)
        guard isAntigravity else { return name }
        return [name, AppIdentity.name("AG"), AppIdentity.metadata(for: row)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct DeskPaneTile: View {
    let pane: DeskPane
    let index: Int
    let state: DeskSeatState
    let now: Double
    let renderer: DeskTerminalRenderer
    let images: DeskImageLoader
    let open: () -> Void
    private var spoken: String {
        let name = pane.activeTab?.accessibleName ?? "空の枠"
        let elapsed = DeskSeatState.elapsed(pane.activeTab, now: now, quiet: state == .quiet)
        let behind = max(0, pane.tabs.count - 1)
        let stale = pane.screen?.stale == true ? " · 更新失敗" : ""
        return "\(name) · \(state.label) · \(elapsed) · 裏 \(behind)\(stale)"
    }
    var body: some View {
        Button(action: open) {
            VStack(spacing: 0) {
                DeskPaneHeading(tab: pane.activeTab, state: state, now: now, behind: max(0, pane.tabs.count - 1))
                DeskTerminalImage(screen: pane.screen, tab: pane.activeTab, renderer: renderer, images: images)
                    .opacity(state.bodyOpacity)
            }
            .background(Color.deskBackground(pane.screen?.theme))
            .overlay(alignment: .top) { DeskPulse(state: state) }
            .border(Color(white: 58 / 255), width: 1)
            .overlay { if state == .unknown { Color.black.opacity(0.12) } }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("desk.pane.\(index)")
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.isButton)
    }
}

private struct DeskPaneHeading: View {
    var sizing = DeskSizing()
    @Environment(\.dynamicTypeSize) private var typeSize
    var tab: DeskTab?
    var state: DeskSeatState
    var now: Double
    var behind: Int
    @ViewBuilder private var details: some View {
        Text(DeskSeatState.elapsed(tab, now: now, quiet: state == .quiet))
            .lineLimit(1).minimumScaleFactor(0.6)
        if behind > 0 { Text("裏 \(behind)").foregroundStyle(.gray).lineLimit(1).minimumScaleFactor(0.6) }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                DeskPulseDot(state: state)
                Text(tab.map { SessionPreview.name($0.row) } ?? "空の枠").lineLimit(1)
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize { details }
            }.frame(minHeight: 16)
            if typeSize.isAccessibilitySize {
                HStack(spacing: 3) { details }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let tab, tab.isAntigravity {
                HStack(spacing: 4) {
                    AppIdentityMark(mark: "AG", size: 13)
                    Text(AppIdentity.name("AG")).fixedSize()
                    if let model = tab.row.sessionStatus?.model, !model.isEmpty {
                        Text(model).fontWeight(.regular).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 2)
            }
        }
        .font(sizing.font(9, weight: .semibold)).padding(.horizontal, 3)
        .background(Color(white: 0.11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((tab?.accessibleName ?? "空の枠") + " · " + state.label)
    }
}
private struct DeskPulse: View {
    var state: DeskSeatState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bright = false
    var body: some View {
        Rectangle().fill(state.tint).frame(height: 2)
            .opacity(state == .working && !reduceMotion ? (bright ? 1 : 0.35) : 1)
            .animation(state == .working && !reduceMotion ? .easeInOut(duration: 1.2).repeatForever(autoreverses: true) : nil, value: bright)
            .task(id: "\(state):\(reduceMotion)") { bright = state == .working && !reduceMotion }
            .accessibilityHidden(true)
    }
}
private struct DeskPulseDot: View {
    var state: DeskSeatState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bright = false
    var body: some View {
        Circle().fill(state.tint).frame(width: 6, height: 6)
            .opacity(state == .working && !reduceMotion ? (bright ? 1 : 0.35) : 1)
            .animation(state == .working && !reduceMotion ? .easeInOut(duration: 1.2).repeatForever(autoreverses: true) : nil, value: bright)
            .task(id: "\(state):\(reduceMotion)") { bright = state == .working && !reduceMotion }
            .accessibilityHidden(true)
    }
}
private extension DeskSeatState {
    var tint: Color {
        switch self {
        case .working, .quiet: .green
        case .waiting: .orange
        case .review: .blue
        case .limited, .error: .red
        default: .gray
        }
    }
}
private extension Color {
    static func deskBackground(_ theme: DeskTheme?) -> Color { Color(cgColor: DeskRGBA.hex((theme ?? .fallback).background).cgColor) }
}

private struct DeskRasterRequest: Hashable {
    var key: DeskRenderKey?
    var needed: Bool
}

private struct DeskTerminalImage: View {
    var sizing = DeskSizing()
    var screen: DeskSnapshot?
    var tab: DeskTab?
    let renderer: DeskTerminalRenderer
    var images: DeskImageLoader? = nil
    var zoom = false
    @Environment(\.displayScale) private var scale
    @State private var rendered = DeskRasterState()
    var body: some View {
        GeometryReader { geometry in
            let rasterScale = zoom ? DeskTerminalRenderer.zoomScale(size: geometry.size, scale: scale) : scale
            let key = screen.flatMap { $0.hasBody && $0.kind != "none" ? DeskRenderKey(screen: $0, size: geometry.size, scale: rasterScale, zoom: zoom) : nil }
            let captured = screen.flatMap { screen in
                images?.usesImage(screen) == true ? images?.frame(tab: screen.tabId, scale: .native) : nil
            }
            ZStack {
                Color.deskBackground(screen?.theme)
                if let captured {
                    let rect = DeskImageLayout.fit(image: CGSize(width: CGFloat(captured.image.width), height: CGFloat(captured.image.height)), in: geometry.size)
                    Image(decorative: captured.image, scale: 1).resizable().interpolation(.high)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                } else if let raster = rendered.displayedRaster(for: key) {
                    Image(decorative: raster.image, scale: rasterScale).resizable().interpolation(.high)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
                if let message = rendered.failureMessage, captured == nil, key != nil, rendered.key == key {
                    Text(message).font(sizing.font(zoom ? 11 : 9)).foregroundStyle(.gray)
                        .multilineTextAlignment(.center).padding(4).background(.black.opacity(0.65))
                        .accessibilityIdentifier("desk.renderFailure")
                } else if let screen, screen.reason != nil || screen.kind == "none" {
                    Text(reason(screen)).font(sizing.font(zoom ? 11 : 9)).foregroundStyle(.gray)
                        .multilineTextAlignment(.center).padding(4).background(.black.opacity(0.65))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if screen?.stale == true || imageFailed {
                    Text("更新失敗").font(sizing.font(8)).padding(2).background(.black.opacity(0.8))
                }
            }
            .task(id: DeskRasterRequest(key: key, needed: captured == nil)) {
                // A future cells fallback must not reveal the raster retained
                // before the first PC image arrived.
                rendered.begin(captured == nil ? key : nil)
                guard captured == nil, let key, let screen, screen.hasBody, screen.kind != "none" else { return }
                let next = await renderer.image(screen, size: geometry.size, scale: rasterScale, zoom: zoom)
                guard !Task.isCancelled else { return }
                rendered.complete(next, for: key)
            }
            .onDisappear { rendered.disappear(zoom: zoom) }
        }
    }
    private var imageFailed: Bool {
        guard let screen, images?.usesImage(screen) == true else { return false }
        return images?.failed(tab: screen.tabId, scale: .native) == true
    }
    private func reason(_ screen: DeskSnapshot) -> String {
        switch screen.reason {
        case "notTerminal": return tab.map { SessionPreview.name($0.row) } ?? "端末以外のタブ"
        case "notStarted": return "未起動"
        case "noProcess": return "プロセスなし"
        case "readFailed": return "画面を取得できません"
        default: return screen.isWaitingForFirstRead ? "読み込み中" : "本文なし"
        }
    }
}

private struct DeskZoomBody: View {
    var sizing = DeskSizing()
    var screen: DeskSnapshot?
    var tab: DeskTab?
    let renderer: DeskTerminalRenderer
    let images: DeskImageLoader
    let onInteraction: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var tiles: [DeskSnapshot] = []
    @State private var scrolled = false
    private var lineCount: Int {
        switch screen?.lines {
        case .cells(let lines): lines.count
        case .text(let lines): lines.count
        default: 0
        }
    }
    private func tileKey(width: CGFloat) -> String {
        // A revision hashes the body. Failure metadata can change independently,
        // and a body missing locally can be repaired under the same revision.
        "\(screen?.rev ?? ""):\(screen?.hasBody ?? false):\(screen?.stale ?? false):\(screen?.reason ?? ""):\(width):\(scale)"
    }
    var body: some View {
        if images.usesImage(screen), let screen, let frame = capturedFrame(screen) {
            capturedBody(screen, frame: frame)
        } else {
            legacyBody.overlay(alignment: .bottomTrailing) { imageFailure }
        }
    }
    private func capturedFrame(_ screen: DeskSnapshot) -> DeskCapturedImage? {
        let imageScale = images.zoomScale(tab: screen.tabId, revision: screen.rev)
        // The native frame remains visible while the larger capture arrives.
        return images.frame(tab: screen.tabId, scale: imageScale) ?? images.frame(tab: screen.tabId, scale: .native)
    }
    private func capturedBody(_ screen: DeskSnapshot, frame: DeskCapturedImage) -> some View {
        return ZStack {
            Color.deskBackground(screen.theme)
            DeskCapturedZoom(frame: frame, background: DeskRGBA.hex((screen.theme ?? .fallback).background),
                             onInteraction: onInteraction)
        }
        .overlay(alignment: .bottomTrailing) { imageFailure }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desk.zoomBody")
    }
    @ViewBuilder private var imageFailure: some View {
        if let screen, images.usesImage(screen),
           screen.stale || images.failed(tab: screen.tabId, scale: images.zoomScale(tab: screen.tabId, revision: screen.rev)) {
            Text("更新失敗").font(sizing.font(8)).padding(2).background(.black.opacity(0.8))
        }
    }
    private var legacyBody: some View {
        GeometryReader { geometry in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: 0) {
                    if tiles.isEmpty || screen?.kind == "none" || screen?.hasBody != true {
                        DeskTerminalImage(screen: screen, tab: tab, renderer: renderer, zoom: true)
                            .frame(width: geometry.size.width, height: max(80, geometry.size.height))
                    } else {
                        ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                            let size = DeskTerminalRenderer.zoomSize(tile, width: geometry.size.width)
                            DeskTerminalImage(screen: tile, tab: tab, renderer: renderer, zoom: true)
                                .frame(width: size.width, height: size.height)
                        }
                    }
                }
            }
            .background(Color.deskBackground(screen?.theme))
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 10 } action: { _, value in scrolled = value }
            .onScrollPhaseChange { _, phase in if phase != .idle { onInteraction() } }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("desk.zoomBody")
            .accessibilityValue((scrolled ? "途中の出力" : "先頭の出力") + " · \(lineCount) 行")
            .task(id: tileKey(width: geometry.size.width)) {
                guard let screen else { tiles = []; return }
                let next = await renderer.zoomTiles(screen, width: geometry.size.width, scale: scale)
                guard !Task.isCancelled else { return }
                tiles = next
            }
        }
    }
}

private struct DeskCapturedZoom: UIViewRepresentable {
    var frame: DeskCapturedImage
    var background: DeskRGBA
    var onInteraction: () -> Void

    func makeUIView(context: Context) -> DeskImageScrollView { DeskImageScrollView() }
    func updateUIView(_ view: DeskImageScrollView, context: Context) {
        view.backgroundColor = UIColor(cgColor: background.cgColor)
        view.onInteraction = onInteraction
        view.show(frame)
    }
}

/// UIKit keeps the pinch anchor, pan bounds and zoom transform on one bitmap.
final class DeskImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let picture = UIImageView()
    private var fittedBounds: CGSize = .zero
    private var needsFit = true
    private var fitting = false
    private var interacted = false
    private var pendingViewport: (scale: CGFloat, center: CGPoint)?
    var onInteraction: () -> Void = {}

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1; maximumZoomScale = 4
        showsVerticalScrollIndicator = false; showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        picture.contentMode = .scaleToFill
        picture.isAccessibilityElement = false
        addSubview(picture)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        isAccessibilityElement = true
        accessibilityIdentifier = "desk.zoomImage"
        accessibilityTraits = .image
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ frame: DeskCapturedImage) {
        let size = CGSize(width: CGFloat(frame.image.width), height: CGFloat(frame.image.height))
        if picture.image?.size != size {
            if interacted, picture.bounds.width > 0, picture.bounds.height > 0 {
                let center = picture.convert(CGPoint(x: bounds.midX, y: bounds.midY), from: self)
                pendingViewport = (zoomScale, CGPoint(x: center.x / picture.bounds.width, y: center.y / picture.bounds.height))
            }
            needsFit = true
        }
        if picture.image?.cgImage !== frame.image { picture.image = UIImage(cgImage: frame.image) }
        accessibilityLabel = "PC の画面の画像 · \(frame.rows) 行"
        updateValue()
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard !fitting, bounds.width > 0, bounds.height > 0, let image = picture.image else { return }
        if needsFit || fittedBounds != bounds.size {
            fitting = true
            defer { fitting = false }
            let viewport = pendingViewport
            pendingViewport = nil
            needsFit = false; fittedBounds = bounds.size
            setZoomScale(1, animated: false)
            picture.frame = CGRect(x: 0, y: 0, width: bounds.width,
                                   height: bounds.width * image.size.height / image.size.width)
            contentSize = picture.frame.size
            if let viewport {
                setZoomScale(viewport.scale, animated: false)
                alignPicture()
                let point = CGPoint(x: picture.frame.minX + viewport.center.x * picture.frame.width - bounds.width / 2,
                                    y: picture.frame.minY + viewport.center.y * picture.frame.height - bounds.height / 2)
                contentOffset = CGPoint(x: min(max(-contentInset.left, point.x), max(-contentInset.left, contentSize.width - bounds.width)),
                                        y: min(max(-contentInset.top, point.y), max(-contentInset.top, contentSize.height - bounds.height)))
            } else {
                alignPicture(); showBottom()
            }
            updateValue()
        } else { alignPicture() }
    }
    private func alignPicture() {
        let next = UIEdgeInsets(top: max(0, bounds.height - picture.frame.height),
                                left: max(0, (bounds.width - picture.frame.width) / 2), bottom: 0, right: 0)
        if contentInset != next { contentInset = next }
    }
    private func showBottom() {
        contentOffset = CGPoint(x: -contentInset.left, y: max(-contentInset.top, contentSize.height - bounds.height))
    }
    private func updateValue() { accessibilityValue = String(format: "%.2f 倍", Double(zoomScale)) }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { if !fitting { alignPicture() }; updateValue() }
    private func markInteracted() { interacted = true; onInteraction() }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { markInteracted() }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { markInteracted() }
    @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
        markInteracted()
        if zoomScale > 1.01 {
            setZoomScale(1, animated: false)
            alignPicture(); showBottom(); updateValue()
        } else {
            let point = tap.location(in: picture)
            let size = CGSize(width: bounds.width / 2, height: bounds.height / 2)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}
