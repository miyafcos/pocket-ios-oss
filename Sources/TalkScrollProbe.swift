import UIKit
import os

/// A separate display window per prepend. Keep two previous callbacks for
/// manual checks and six for the motion fit. The small review room records
/// message bounds in content coordinates, shared between layout changes.
struct TalkPageFrames {
    struct Frame {
        let time, stamp, y, height, viewport: Double
        let older: Int
        var drag = false, track = false, decel = false
        var touches = 0
        var finger: Double?
        var correction = 0.0
        var line41Y: Double?
        var rows: [Int: CGRect] = [:]

        var visibleCursor: Int? {
            let center = y + viewport / 2
            return rows.lazy.filter { $0.value.maxY > y && $0.value.minY < y + viewport }
                .min { abs($0.value.midY - center) < abs($1.value.midY - center) }?.key
        }
        func sample(cursor: Int?) -> [String: Double] {
            var v: [String: Double] = ["time": time, "stamp": stamp, "y": y, "height": height,
                "viewport": viewport, "older": Double(older), "drag": drag ? 1 : 0,
                "track": track ? 1 : 0, "decel": decel ? 1 : 0]
            v["touches"] = Double(touches)
            v["correction"] = correction
            v["finger"] = finger
            v["line41Y"] = line41Y
            if let cursor, let frame = rows[cursor] {
                v["cursor"] = Double(cursor)
                v["lineY"] = frame.maxY - y
                v["visible"] = frame.maxY > y && frame.minY < y + viewport ? 1 : 0
            }
            return v
        }
    }
    struct Page {
        let until: Double
        let cursor: Int?
        var frames: [[String: Double]]
    }
    private let preRoll: Int
    private var recent: [Frame] = []
    private(set) var pages: [Page] = []
    init(review: Bool = false) { preRoll = review ? 6 : 2 }

    mutating func record(_ frame: Frame) {
        if let last = recent.last, last.older != frame.older {
            let cursor = last.visibleCursor
            let before = recent.map { $0.sample(cursor: cursor) }
            // Several joins before one display callback are a measurement gap,
            // not one well-measured page. Empty windows cannot pass the UI checks.
            let missed = min(7, max(0, frame.older - last.older - 1))
            if missed > 0 {
                pages.append(contentsOf: repeatElement(Page(until: -.infinity, cursor: nil, frames: []), count: missed))
            }
            pages.append(Page(until: frame.time + 1.3, cursor: cursor, frames: before))
            if pages.count > 8 { pages.removeFirst(pages.count - 8) }
        }
        for i in pages.indices.reversed() {
            guard pages[i].until >= frame.time else { continue }
            let cursor = pages[i].cursor
            if pages[i].frames.count < 180 { pages[i].frames.append(frame.sample(cursor: cursor)) }
        }
        if recent.count == preRoll { recent.removeFirst() }
        recent.append(frame)
    }
}

/// Only installed for the fixed-count performance runs. Time on the main
/// run loop independently of the display link: a delayed display callback
/// alone is not evidence that the main thread was unavailable.
@MainActor private final class TalkLongProbe {
    // An early XCTest snapshot can spend its entire 30 s timeout walking
    // the initial stack. Ask it to wait off the accessibility tree until
    // the last row is laid out and the height survives a sample interval.
    private var readyID = ProcessInfo.processInfo.environment["POCKET_LONG_PROBE_ID"].flatMap(UUID.init(uuidString:))
    func signalReady() {
        guard let readyID else { return }
        self.readyID = nil
        let name = "dev.miyazaki.pocket.talk.ready." + readyID.uuidString
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(rawValue: name as CFString), nil, nil, true)
    }

    private var link: [[Double]] = []
    private var pulses: [Double] = []
    private var lastFrame: [Double]?
    private var previousPulse = 0.0
    private var stillSince = 0.0
    private var stillFrames = 0
    private var finished = false
    private var started = false

    func pulse() {
        let now = ProcessInfo.processInfo.systemUptime
        if started, !finished, pulses.count < 3000 { pulses.append(now) }
        previousPulse = now
    }

    func record(_ frame: TalkPageFrames.Frame) {
        guard !finished, link.count < 3000 else { return }
        let moving = frame.track || frame.drag || frame.decel
        let row: [Double] = [frame.time, frame.y, frame.height, Double(frame.older), moving ? 1.0 : 0.0,
                   frame.decel ? 1.0 : 0.0, frame.line41Y.map { $0 + frame.y } ?? -1]
        if !started, moving || frame.older > 0 {
            started = true
            if let lastFrame { link.append(lastFrame) }
            if previousPulse > 0 { pulses.append(previousPulse) }
        }
        defer { lastFrame = row }
        guard started else { return }
        link.append(row)
        // A stall can be longer than the entire settling window. Always
        // collect the tick that resumes, and enough subsequent stable ticks.
        if frame.older > 0, !moving, let previous = lastFrame,
           abs(row[1] - previous[1]) <= 0.5, abs(row[2] - previous[2]) <= 0.5,
           abs(row[6] - previous[6]) <= 0.5 {
            if stillFrames == 0 { stillSince = frame.time }
            stillFrames += 1
            finished = stillFrames >= 5 && frame.time - stillSince >= 1.5
        } else { stillFrames = 0 }
    }

    func addMemory(to sample: inout [String: Double]) {
        var info = mach_task_basic_info()
        let capacity = MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            sample["rssMiB"] = Double(info.resident_size) / 1_048_576
            sample["peakMiB"] = Double(info.resident_size_max) / 1_048_576
        }
    }

    func export(_ current: [String: Double]) -> [String: Any] {
        let result = TalkScrollStubFixture.delivery
        return ["current": current, "display": link, "pulses": pulses,
                "response": result.time, "pictures": result.pictures]
    }
}

/// Read-only measurements for the opt-in local streaming fixture. No scroll writes.
@MainActor final class TalkScrollProbe {
    private var offsetObservation: NSKeyValueObservation?
    private weak var observedScroll: UIScrollView?
    private var correction = 0.0
    private let readScroll: () -> UIScrollView?
    private let following: () -> Bool
    private let metrics: () -> [String: Double]
    private let readHistoryRevision: () -> Int
    private var history = TalkPageFrames(review: TalkScrollStubFixture.reviewPages)
    private var longRun: TalkLongProbe?
    private var samples: [[String: Double]] = []
    private weak var pendingLabel: TalkProbeLabel?
    // XCTest can wait 60 seconds for app idleness after releasing a touch. Keep
    // the measured interaction and first history second after the live ring moves on.
    private var gestureSamples: [[String: Double]] = []
    private var historySamples: [[String: Double]] = []
    private var wasTouching = false
    private var gestureUntil = 0.0
    private var historyUntil = 0.0
    private var refreshActions = 0
    private weak var observedRefreshControl: UIRefreshControl?
    private let refreshActionID = UIAction.Identifier(rawValue: "talk.scroll.probe." + UUID().uuidString)

    init(in view: UIView, scroll: @escaping () -> UIScrollView?, following: @escaping () -> Bool,
         metrics: @escaping () -> [String: Double] = { [:] }, historyRevision: @escaping () -> Int = { 0 }) {
        readScroll = scroll; self.following = following; self.metrics = metrics; readHistoryRevision = historyRevision
        guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return }
        let label = TalkProbeLabel()
        label.probe = self
        label.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        label.alpha = 0.02; label.isUserInteractionEnabled = false
        label.isAccessibilityElement = true
        pendingLabel = label
        view.addSubview(label)
        let clock = TalkScrollProbeClock(probe: self)
        if TalkScrollStubFixture.longCount != nil {
            longRun = TalkLongProbe()
            let pulse = Timer(timeInterval: 0.01, target: clock, selector: #selector(TalkScrollProbeClock.pulse(_:)),
                              userInfo: nil, repeats: true)
            RunLoop.main.add(pulse, forMode: .common)
        }
        sample()
        let timer = Timer(timeInterval: 0.1, target: clock, selector: #selector(TalkScrollProbeClock.tick(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        let frames = TalkScrollHistoryClock(probe: self)
        let display = CADisplayLink(target: frames, selector: #selector(TalkScrollHistoryClock.tick(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        display.add(to: .main, forMode: .common)
    }

    fileprivate func frameSample(_ display: CADisplayLink) {
        guard let scroll = readScroll() else { return }
        let time = ProcessInfo.processInfo.systemUptime
        var frame = TalkPageFrames.Frame(time: time, stamp: display.timestamp, y: scroll.contentOffset.y,
            height: scroll.contentSize.height, viewport: scroll.bounds.height, older: readHistoryRevision(),
            drag: scroll.isDragging, track: scroll.isTracking, decel: scroll.isDecelerating)
        // A normal finger or inertia step is much smaller than half a screen
        // here. The review fixture prepends over two screens in one offset write.
        // Observe that write separately from motion accrued during a stalled tick.
        if TalkScrollStubFixture.reviewPages, observedScroll !== scroll {
            observedScroll = scroll
            offsetObservation = scroll.observe(\.contentOffset, options: [.old, .new]) { [weak self] view, change in
                guard let old = change.oldValue, let new = change.newValue else { return }
                MainActor.assumeIsolated {
                    let delta = new.y - old.y
                    if abs(delta) > view.bounds.height / 2 { self?.correction += delta }
                }
            }
        }
        frame.correction = correction; correction = 0
        frame.touches = scroll.panGestureRecognizer.numberOfTouches
        if scroll.isDragging, frame.touches > 0 {
            frame.finger = scroll.panGestureRecognizer.location(in: scroll.window).y
        }
        TalkTranscriptMetrics.fill(&frame, scroll: scroll)
        if let longRun { longRun.record(frame) }
        else { history.record(frame) }
    }

    /// SwiftUI merges the ProgressView into the button's accessibility node.
    /// Require a visible, animating indicator in the button's frame in this fixture.
    private func spinner(in view: UIView) -> CGPoint? {
        guard !view.isHidden, view.alpha > 0.01, view.window != nil else { return nil }
        if let indicator = view as? UIActivityIndicatorView, indicator.isAnimating, !view.bounds.isEmpty {
            let frame = view.convert(view.bounds, to: nil)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        for child in view.subviews {
            if let point = spinner(in: child) { return point }
        }
        return nil
    }

    fileprivate func pulse() { longRun?.pulse() }

    fileprivate func sample() {
        if let scroll = readScroll() {
            // The transcript is mounted later. Before the first sample snapshot()
            // returns nil, which would expose an empty JSON string to XCTest.
            defer {
                if let label = pendingLabel, !samples.isEmpty {
                    label.accessibilityIdentifier = "talk.scroll.sample"
                    pendingLabel = nil
                }
            }
            if let control = scroll.refreshControl, control !== observedRefreshControl {
                observedRefreshControl?.removeAction(identifiedBy: refreshActionID, for: .valueChanged)
                observedRefreshControl = control
                control.addAction(UIAction(identifier: refreshActionID) { [weak self] _ in
                    self?.refreshActions += 1
                }, for: .valueChanged)
            }
            let bottom = max(-scroll.adjustedContentInset.top,
                             scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            var value: [String: Double] = [
                "time": ProcessInfo.processInfo.systemUptime, "y": scroll.contentOffset.y,
                "gap": bottom - scroll.contentOffset.y, "height": scroll.contentSize.height,
                "viewport": scroll.bounds.height, "drag": scroll.isDragging ? 1 : 0,
                "track": scroll.isTracking ? 1 : 0, "decel": scroll.isDecelerating ? 1 : 0,
                "pin": following() ? 1 : 0,
                "insetTop": scroll.adjustedContentInset.top,
                "insetBottom": scroll.adjustedContentInset.bottom,
                "hasRefresh": scroll.refreshControl == nil ? 0 : 1,
                "refreshHeight": Double(scroll.refreshControl?.bounds.height ?? 0),
                "refreshEnabled": scroll.refreshControl?.isEnabled == true ? 1 : 0,
                "refresh": scroll.refreshControl?.isRefreshing == true ? 1 : 0,
                "refreshActions": Double(refreshActions)
            ]
            value.merge(metrics(), uniquingKeysWith: { _, new in new })
            value["viewportTop"] = scroll.convert(scroll.bounds, to: nil).minY
            if TalkScrollStubFixture.reviewShort, let point = spinner(in: scroll) {
                value["spinnerX"] = point.x; value["spinnerY"] = point.y
            }
            if let longRun {
                longRun.addMemory(to: &value)
                if value["canOlder"] == 1, value["lastRowY"] != nil, samples.last?["height"] == value["height"] {
                    longRun.signalReady()
                }
                samples = [value]
                return
            }
            let touching = scroll.isTracking || scroll.isDragging
            if touching && !wasTouching {
                // Keep the actual sample immediately before the finger arrived.
                gestureSamples = samples.last.map { [$0] } ?? []
            }
            if !touching && wasTouching { gestureUntil = value["time"]! + 1.5 }
            if touching || value["time"]! <= gestureUntil {
                if gestureSamples.count == 100 { gestureSamples.removeFirst() }
                gestureSamples.append(value)
            }
            wasTouching = touching
            let olderChanged = samples.last?["older"] != nil && samples.last?["older"] != value["older"]
            if samples.count == 100 { samples.removeFirst() }
            samples.append(value)
            if olderChanged {
                if value["time"]! > historyUntil { historySamples = Array(samples.suffix(3)) }
                else { historySamples.append(value) }
                historyUntil = value["time"]! + 1.3
            } else if value["time"]! <= historyUntil { historySamples.append(value) }
            if historySamples.count > 100 { historySamples.removeFirst() }
        }
    }

    // Build the export only when accessibility actually asks, never on the
    // timer or display link. Preserve the single-page format for manual tests.
    fileprivate func snapshot() -> String? {
        guard let value = samples.last else { return nil }
        if let longRun {
            guard let data = try? JSONSerialization.data(withJSONObject: longRun.export(value)) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        var payload: [String: Any] = ["current": value, "samples": samples,
            "gesture": gestureSamples, "history": historySamples]
        if TalkScrollStubFixture.reviewPages { payload["historyPages"] = history.pages.map(\.frames) }
        else { payload["historyFrames"] = history.pages.last?.frames ?? [] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

@MainActor private final class TalkProbeLabel: UILabel {
    weak var probe: TalkScrollProbe?
    override var accessibilityLabel: String? {
        get { probe?.snapshot() }
        set { super.accessibilityLabel = newValue }
    }
}

/// Plain storage avoids invalidating the transcript while measuring its renders
/// and row geometry. It is inactive outside explicitly requested measurements.
@MainActor enum TalkTranscriptMetrics {
    private final class Values {
        var bodies = 0
        var builds = 0
        var rowBuilds = 0
        var olderRequests = 0
        var olderStarted = 0
        var olderCancelled = 0
        var frames: [String: CGRect] = [:]
        var last: (id: String, frame: CGRect)?
        var selectionFrame: CGRect?
    }
    private static let values = NSMapTable<TalkStore, Values>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private static func capture(_ store: TalkStore) -> Values {
        if let found = values.object(forKey: store) { return found }
        let result = Values()
        values.setObject(result, forKey: store)
        return result
    }
    // The stream fixture uses unique cursors, so the first occurrence is :0.
    private static let markers = [3, 41, 43, 45].map { (id: "cursor:\($0):0", key: "line\($0)Y") }
    static func isMarker(_ id: String) -> Bool { markers.contains { $0.id == id } }
    static func bodyEvaluated(_ store: TalkStore) {
        guard TalkLaunch.measuring else { return }
        capture(store).bodies += 1
    }
    static func count(_ store: TalkStore) -> Int { TalkLaunch.measuring ? values.object(forKey: store)?.bodies ?? 0 : 0 }
    static func contentBuilt(_ store: TalkStore) {
        guard TalkLaunch.measuring else { return }
        capture(store).builds += 1
    }
    static func buildCount(_ store: TalkStore) -> Int { TalkLaunch.measuring ? values.object(forKey: store)?.builds ?? 0 : 0 }
    /// The rows' own pass (TalkTranscriptRows): every row is visited, so this is the
    /// count that grows with the room.
    static func rowsBuilt(_ store: TalkStore) {
        guard TalkLaunch.measuring else { return }
        capture(store).rowBuilds += 1
    }
    static func historyRequested(_ store: TalkStore) {
        guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return }
        capture(store).olderRequests += 1
    }
    static func historyStarted(_ store: TalkStore) {
        guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return }
        capture(store).olderStarted += 1
    }
    static func historyCancelled(_ store: TalkStore) {
        guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return }
        capture(store).olderCancelled += 1
    }
    private static let geometryLogger = Logger(subsystem: "dev.miyazaki.pocket", category: "TalkGeometry")
    static func geometryAction(_ frame: CGRect, rowID: String, store: TalkStore, coordinates: String = "global",
                               receiver: String = "TalkTranscriptView.measuredRow") {
        guard TalkLaunch.measuring else { return }
        geometryLogger.notice("receiver=\(receiver, privacy: .public) row=\(rowID, privacy: .public) coordinates=\(coordinates, privacy: .public) y=\(Double(frame.minY)) t=\(ProcessInfo.processInfo.systemUptime)")
    }
    static func recordSelection(_ frame: CGRect, store: TalkStore) {
        guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return }
        geometryAction(frame, rowID: "selection", store: store, coordinates: "content", receiver: "TalkSelectionPosition")
        capture(store).selectionFrame = frame
    }
    static func record(_ frame: CGRect, rowID: String, store: TalkStore) {
        guard TalkLaunch.measuring else { return }
        let v = capture(store)
        if isMarker(rowID) { v.frames[rowID] = frame }
        if store.rows.last?.id == rowID { v.last = (rowID, frame) }
    }
    private static let stores = NSMapTable<UIScrollView, TalkStore>.weakToWeakObjects()
    static func fill(_ frame: inout TalkPageFrames.Frame, scroll: UIScrollView) {
        guard TalkLaunch.measuring, let store = stores.object(forKey: scroll) else { return }
        if TalkScrollStubFixture.reviewPages { frame.rows = store.viewMemory.reviewFrames }
        if let bounds = values.object(forKey: store)?.frames["cursor:41:0"] {
            frame.line41Y = scroll.convert(bounds, to: nil).minY
        }
    }
    static func sample(_ store: TalkStore, scroll: UIScrollView? = nil) -> [String: Double] {
        guard TalkLaunch.measuring else { return [:] }
        if let scroll, stores.object(forKey: scroll) !== store { stores.setObject(store, forKey: scroll) }
        let captured = values.object(forKey: store)
        var result: [String: Double] = [:]
        result["olderRequests"] = Double(captured?.olderRequests ?? 0)
        result["olderStarted"] = Double(captured?.olderStarted ?? 0)
        result["olderCancelled"] = Double(captured?.olderCancelled ?? 0)
        result["bodies"] = Double(captured?.bodies ?? 0)
        result["builds"] = Double(captured?.builds ?? 0)
        result["rowBuilds"] = Double(captured?.rowBuilds ?? 0)
        result["events"] = Double(store.events.count)
        result["older"] = Double(store.olderRevision)
        result["revision"] = Double(store.revision)
        result["olderFailed"] = store.olderError == nil ? 0 : 1
        result["loadingOlder"] = store.loadingOlder ? 1 : 0
        result["canOlder"] = store.canLoadOlder ? 1 : 0
        if let contentFrame = captured?.selectionFrame {
            let frame = scroll?.convert(contentFrame, to: nil) ?? contentFrame
            result["cardBottomY"] = Double(frame.maxY)
            result["cardHeight"] = Double(frame.height)
        }
        for marker in markers {
            if let frame = captured?.frames[marker.id] {
                result[marker.key] = (scroll?.convert(frame, to: nil) ?? frame).minY
            }
        }
        if let last = captured?.last, last.id == store.rows.last?.id {
            result["lastRowY"] = (scroll?.convert(last.frame, to: nil) ?? last.frame).minY
        }
        return result
    }
}

/// Timer retains this target, which releases itself on the first tick after its
/// weak probe disappears. Work in sample() does not extend the 100 ms cadence.
@MainActor private final class TalkScrollProbeClock: NSObject {
    weak var probe: TalkScrollProbe?
    init(probe: TalkScrollProbe) { self.probe = probe; super.init() }
    @objc func pulse(_ timer: Timer) {
        guard let probe else { timer.invalidate(); return }
        probe.pulse()
    }
    @objc func tick(_ timer: Timer) {
        guard let probe else { timer.invalidate(); return }
        probe.sample()
    }
}

@MainActor private final class TalkScrollHistoryClock: NSObject {
    weak var probe: TalkScrollProbe?
    init(probe: TalkScrollProbe) { self.probe = probe; super.init() }
    @objc func tick(_ display: CADisplayLink) {
        guard let probe else { display.invalidate(); return }
        probe.frameSample(display)
    }
}
