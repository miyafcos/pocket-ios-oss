import SwiftUI
import UIKit
import Observation

@MainActor final class DeskAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        DeskOrientation.allowed
    }
    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        HermesImageLoader.shared.purge()
        TalkRenderCache.shared.purge()
    }
}

struct DeskIdlePolicy: Sendable {
    var lastInteraction = Date()
    func keepsAwake(active: Bool, now: Date) -> Bool {
        active && now.timeIntervalSince(lastInteraction) < 30 * 60
    }
}

@MainActor @Observable
final class DeskOrientation {
    static var allowed: UIInterfaceOrientationMask = .portrait
    private(set) var ready = false
    private(set) var closing = false
    private(set) var rotationError = false
    @ObservationIgnored weak var controller: UIViewController?
    @ObservationIgnored private var idle = DeskIdlePolicy()

    func open(in controller: UIViewController) async {
        guard self.controller == nil, !closing else { return }
        self.controller = controller
        Self.allowed = .landscape
        request(.landscape)
        _ = await waitForOrientation(landscape: true)
        guard !closing else { return }
        ready = true
    }
    func close() async -> Bool {
        closing = true; ready = false
        UIApplication.shared.isIdleTimerDisabled = false
        Self.allowed = .portrait
        request(.portrait)
        return await waitForOrientation(landscape: false)
    }
    func restore() {
        UIApplication.shared.isIdleTimerDisabled = false
        Self.allowed = .portrait
        if !closing { request(.portrait) }
    }
    func interacted() { idle.lastInteraction = Date() }
    func updateIdle(active: Bool, now: Date) {
        UIApplication.shared.isIdleTimerDisabled = !closing && idle.keepsAwake(active: active, now: now)
    }

    private func request(_ mask: UIInterfaceOrientationMask) {
        rotationError = false
        if DeskStubFixture.active, TalkLaunch.argument("-PocketDeskRotationFailure") == "YES", mask.contains(.landscapeLeft) {
            rotationError = true; return
        }
        guard let scene = controller?.view.window?.windowScene else { rotationError = true; return }
        func notify(_ viewController: UIViewController) {
            viewController.setNeedsUpdateOfSupportedInterfaceOrientations()
            viewController.setNeedsUpdateOfHomeIndicatorAutoHidden()
            for child in viewController.children { notify(child) }
            if let presented = viewController.presentedViewController { notify(presented) }
        }
        if let root = controller?.view.window?.rootViewController { notify(root) }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] _ in
            Task { @MainActor in self?.rotationError = true }
        }
    }
    private func waitForOrientation(landscape: Bool) async -> Bool {
        // Scene orientation is authoritative; app.frame can retain portrait bounds.
        // A refused rotation must still leave a working way out of the cover.
        for _ in 0..<30 {
            if let scene = controller?.view.window?.windowScene,
               (landscape ? scene.effectiveGeometry.interfaceOrientation.isLandscape : scene.effectiveGeometry.interfaceOrientation.isPortrait) { return true }
            // A portrait error can precede a late rotation; observe the full window.
            if rotationError && landscape { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        rotationError = true
        return false
    }
}

@MainActor @Observable
final class DeskPresentation: Identifiable {
    let id = UUID()
    let portraitWidth: CGFloat
    let model: DeskModel
    let orientation: DeskOrientation
    private(set) var destination: Destination?
    private(set) var portraitRestored = false
    @ObservationIgnored private var closingTask: Task<Void, Never>?

    @ObservationIgnored private let closeOrientation: @MainActor () async -> Bool

    init(base: String, portraitWidth: CGFloat, closeOrientation: (@MainActor () async -> Bool)? = nil) {
        let orientation = DeskOrientation()
        self.orientation = orientation
        self.closeOrientation = closeOrientation ?? { await orientation.close() }
        self.portraitWidth = portraitWidth
        model = DeskModel(base: base)
    }
    func close(to destination: Destination? = nil, dismiss: @escaping @MainActor () -> Void) {
        guard closingTask == nil else { return }
        self.destination = destination
        model.close()
        closingTask = Task {
            var portrait = await closeOrientation()
            if !portrait { portrait = await closeOrientation() }
            if !portrait { self.destination = nil }
            self.portraitRestored = portrait
            dismiss()
        }
    }
}

struct DeskOpenAction: Sendable {
    let open: @MainActor @Sendable (CGFloat) -> Void
    @MainActor func callAsFunction(width: CGFloat) { open(width) }
}
private struct DeskOpenKey: EnvironmentKey {
    static let defaultValue = DeskOpenAction(open: { _ in })
}
extension EnvironmentValues {
    var openDesk: DeskOpenAction {
        get { self[DeskOpenKey.self] }
        set { self[DeskOpenKey.self] = newValue }
    }
}

struct DeskContainer: UIViewControllerRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    let presentation: DeskPresentation
    let dismiss: @MainActor () -> Void
    func makeUIViewController(context: Context) -> DeskHostingController {
        DeskHostingController(rootView: DeskScreen(presentation: presentation, dismiss: dismiss, scenePhase: scenePhase),
                              orientation: presentation.orientation)
    }
    func updateUIViewController(_ controller: DeskHostingController, context: Context) {
        controller.rootView = DeskScreen(presentation: presentation, dismiss: dismiss, scenePhase: scenePhase)
    }
}

@MainActor final class DeskHostingController: UIHostingController<DeskScreen> {
    let orientation: DeskOrientation
    init(rootView: DeskScreen, orientation: DeskOrientation) {
        self.orientation = orientation
        super.init(rootView: rootView)
        view.backgroundColor = .black
    }
    @available(*, unavailable) required dynamic init?(coder aDecoder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { DeskOrientation.allowed }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await orientation.open(in: self) }
    }
}
