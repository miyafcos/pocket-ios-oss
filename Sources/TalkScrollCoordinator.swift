import SwiftUI
import UIKit
import Observation
import Synchronization

/// The sole owner of automatic bottom scrolling. SwiftUI keeps its own delegate;
/// observation reports resolved layout, including delayed markdown and keyboards.
@MainActor @Observable final class TalkScrollCoordinator: NSObject {
    @ObservationIgnored private(set) var state = TalkFollowState()
    // Measuring overlay: bottom-placement requests issued by this owner.
    private(set) var follows = 0
    // Actual bottom placements, separate from the accepted requests above.
    private(set) var moves = 0
    private(set) var nearBottom = true
    @ObservationIgnored private let store: TalkStore
    @ObservationIgnored private let motion: MotionSettings
    @ObservationIgnored private weak var scroll: UIScrollView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingAnimation = false
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var animationStart = 0.0
    @ObservationIgnored private var animationY: CGFloat = 0
    @ObservationIgnored private var animationDuration = 0.0
    @ObservationIgnored private var animationMoved = false
    // A placement lives for one reader operation. Network completion, geometry,
    // deferred UIKit writes and animation completion must still name this object.
    // Detaching stops writes and continuation, but does not end an accepted page.
    // The store says when the rows stop being the conversation they were drawn for.
    // Fields of the snapshot cannot: a saved copy is drawn before any read, so the
    // read that only names its conversation looked like another one, and sent a
    // reader who had scrolled up to the newest line (review of this owner, 2026-12-12).
    struct Conversation: Equatable, Sendable {
        let generation: Int
        @MainActor init(_ store: TalkStore) { generation = store.conversationGeneration }
    }
    // A frame belongs to a page of a conversation, not to an operation: in content
    // coordinates it changes only when the layout does. Naming the operation here
    // made every hold change rebuild every row of the room to restamp its frame.
    struct Layout: Equatable, Sendable {
        let conversation: Conversation
        let page: Int
    }
    struct Measurement: Equatable, Sendable {
        var layout: Layout
        let frame: CGRect
        let showsHeader: Bool
        // Geometry is sampled before SwiftUI delivers its action. A fold can
        // move a row on the very same page. Order samples, not callbacks.
        private static let sequence = Atomic<UInt64>(0)
        fileprivate static var nextSample: UInt64 { sequence.load(ordering: .relaxed) }
        fileprivate let sample = sequence.wrappingAdd(1, ordering: .relaxed).oldValue

        // A second evaluation of identical geometry needs no new action.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.layout == rhs.layout && lhs.frame == rhs.frame && lhs.showsHeader == rhs.showsHeader
        }
    }
    fileprivate struct Anchor {
        var id: String
        var frame: CGRect
        var showsHeader: Bool
        var page: Int
        var eventKey: String?
        var day: Date?
        // The manual path restores the captured offset. A moving reader instead
        // gets the row delta added to the current offset, including during a fling.
        var offset: CGFloat?

        mutating func advance(to measured: Measurement) -> CGFloat {
            // Only a folded name belongs above the text. An expansion at the
            // bottom of a row with the same header never shifts its first line.
            var delta = measured.frame.minY - frame.minY
            if showsHeader != measured.showsHeader { delta += measured.frame.height - frame.height }
            frame = measured.frame
            showsHeader = measured.showsHeader
            page = measured.layout.page
            if let offset { self.offset = offset + delta }
            return delta
        }
    }
    fileprivate struct Gap {
        let offset: CGFloat
        let height: CGFloat
        var distance: CGFloat { height - offset }
        var tail: Int?
        var placed = false
    }
    @MainActor @Observable fileprivate final class Hold {
        enum Kind { case newest, reading, automatic, manual, row, confirm }
        let kind: Kind
        let id = UUID()
        let conversation: Conversation
        let page: Int
        let target: String?
        let wasFollowing: Bool
        // An expired wait still accepts a genuine late measurement until
        // the reader explicitly asks again or moves up.
        enum Placement { case ready, waiting, interruptible }
        var placement = Placement.ready
        var waiting: Bool { placement != .ready }
        @ObservationIgnored var deadline: Task<Void, Never>?
        func placed() {
            deadline?.cancel()
            deadline = nil
            placement = .ready
        }
        var anchorID: String?
        @ObservationIgnored var anchor: Anchor?
        // Compensation for notices appearing while the first live head is pending.
        @ObservationIgnored var readingTranslation: CGFloat = 0
        // Shrinking content can move a resting reader before the row reports
        // the same move. Only the next frame of this hold can use that credit.
        @ObservationIgnored var readingTrim: CGFloat = 0
        @ObservationIgnored var beforeResize: CGFloat?
        // Conversely, a frame can lead the native size by more than one turn.
        @ObservationIgnored var readingTarget: (y: CGFloat, revision: Int)?
        @ObservationIgnored var gap: Gap?
        @ObservationIgnored var source: ManualSource?
        // A new gesture changes a pending manual placement from a fixed
        // destination to a single translation of the reader's live position.
        @ObservationIgnored var followsGesture = false
        @ObservationIgnored var restoring = false
        @ObservationIgnored var retry: Task<Void, Never>?
        @ObservationIgnored var queued = false
        @ObservationIgnored var moving = false
        init(_ kind: Kind, store: TalkStore, target: String? = nil) {
            self.kind = kind
            self.conversation = Conversation(store)
            self.page = store.olderRevision
            self.target = target
            self.wasFollowing = store.followingNewest
        }
    }
    private var hold: Hold
    private var flight: Hold?
    var pageInFlight: Bool { flight != nil }
    var rowTargetID: String? { hold.target }
    var historyReadActive: Bool { hold.kind == .manual }
    var historyAnchorID: String? { historyReadActive ? hold.anchorID : nil }
    var olderAnchorID: String? { hold.kind == .automatic ? hold.anchorID : nil }
    var layout: Layout {
        Layout(conversation: Conversation(store), page: store.olderRevision)
    }
    /// The current hold; a move started for it (a jump, a reveal) completes only for it.
    var operation: UUID { hold.id }
    var canReadManually: Bool { store.canLoadOlder && flight == nil && hold.placement != .waiting }
    @ObservationIgnored private var attachment = 0
    @ObservationIgnored private var restingTopInset: CGFloat = 0
    @ObservationIgnored private var previousOffsetY: CGFloat?
    #if DEBUG
    // Hosted tests follow one bubble through the initial read and prepend.
    @ObservationIgnored var sampleRow: (id: String, record: (CGRect) -> Void)?
    @ObservationIgnored private(set) var reportingPasses = 0
    #endif
    @ObservationIgnored private var historyFrames: [String: Measurement] = [:]
    @ObservationIgnored private var olderCheckQueued = false
    // The reader is on the way up: set by their own upward movement within reach of
    // the top and kept through a page in flight and a refresh that holds the room,
    // so letting go before the check runs loses nothing. Their movement toward the
    // newest, being out of reach at a check, a jump, the return to the newest and
    // leaving the room clear it.
    @ObservationIgnored private(set) var olderWanted = false
    // A failed page, or one whose cursor stood still, came round again or went
    // missing, waits for an upward movement in a later gesture: a touch alone,
    // or the rest of the same gesture, does not ask again.
    @ObservationIgnored private var olderPausedAt: Int?
    @ObservationIgnored private var gestures = 0
    @ObservationIgnored private var automaticGesture: Int?
    /// When the reader last began reading: a gesture, a jump, a button or pull read.
    @ObservationIgnored private(set) var readingBeganAt: ContinuousClock.Instant?
    // Ends with the climb (a jump, the newest, leaving the room): a page that
    // lands into a room that has moved on does not carry the climb on.
    @ObservationIgnored private var olderEpoch = 0
    // Cursors asked for in this climb, so a cursor that comes round again stops it.
    @ObservationIgnored private var olderAsked: Set<String> = []
    @ObservationIgnored private(set) var olderAutoRequests = 0
    @ObservationIgnored private(set) var olderHolds = 0
    // Set when a page asked for on the way up has come back, until the reader
    // follows the newest again: no revision animation may carry the prepend that
    // the anchor holds (the button path has historyReadActive for the same reason).
    private(set) var olderLanded = false
    /// The next page is asked for while the top of the transcript is within this many viewports.
    static let olderLookahead: CGFloat = 2

    init(store: TalkStore, motion: MotionSettings) {
        self.store = store; self.motion = motion
        hold = Hold(.newest, store: store)
        super.init()
        if store.selectionCardOpen { state.pickerChanged(open: true, distance: 0) }
        observeOlderGate()
    }
    /// A refresh holds the room (canLoadOlder is false while it runs). A reader who
    /// reached the top meanwhile gets the page when it ends, without moving again.
    private func observeOlderGate() {
        withObservationTracking { _ = store.canLoadOlder } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeOlderGate()
                self.requestOlderCheck()
            }
        }
    }
    private func pauseWrites() {
        attachment += 1
        hold.beforeResize = nil
        hold.readingTrim = 0
        hold.readingTarget = nil
        hold.retry?.cancel()
        hold.retry = nil
        hold.queued = false
        cancelFollow()
    }
    @discardableResult private func take(_ kind: Hold.Kind, target: String? = nil, anchorID: String? = nil) -> Hold {
        pauseWrites()
        hold.deadline?.cancel()
        let releasedRow = hold.kind == .row || (hold.kind == .reading && hold.anchorID != nil)
        if target != nil || hold.target != nil { store.viewMemory.keepNeighbors(of: target) }
        hold = Hold(kind, store: store, target: target)
        selectAnchor(anchorID)
        if releasedRow { forgetUnreportedFrames() }
        return hold
    }
    // The store can paint the replacement while loadOlder is still waiting for
    // reservations. A cursor by itself cannot identify a row across that boundary.
    func synchronizeConversation() {
        let current = Conversation(store)
        guard current != hold.conversation else { return }
        historyFrames = [:]
        renderedIDs = nil
        firstRequestedSample = [:]
        visible = nil
        endClimb()
        olderPausedAt = nil
        readingBeganAt = .now
        take(.newest)
        var next = state
        next.followNewest()
        update(next)
        requestFollow()
    }
    private func owns(_ owner: Hold) -> Bool {
        owner === hold && owner.conversation == Conversation(store)
    }
    var historyProbe: [String: Double] {
        var cursor = -1
        if let id = historyAnchorID, let row = store.rows.first(where: { $0.id == id }), case .event(let event) = row.kind {
            cursor = event.cursor ?? -1
        }
        let gap = hold.gap
        let anchor = historyReadActive ? hold.anchor : nil
        let screenY = anchor.flatMap { row in row.offset.map { row.frame.maxY - $0 } }
        return ["historyAnchorCursor": Double(cursor), "historyRestingInset": Double(restingTopInset),
         "historyCaptureOffset": Double(gap?.offset ?? -9999),
         "historyCaptureHeight": Double(gap?.height ?? -9999),
         "historyAnchorScreenY": Double(screenY ?? -9999),
         "historyAnchorContentY": Double(anchor?.frame.maxY ?? -9999),
         "historySavedGap": Double(gap?.distance ?? -9999),
         "manualButton": hold.source == .button ? 1 : 0, "manualPull": hold.source == .pull ? 1 : 0,
         "olderAuto": Double(olderAutoRequests), "olderHolds": Double(olderHolds)]
    }
    var userIsScrolling: Bool {
        state.phase.isUserScrolling || scroll?.isTracking == true || scroll?.isDragging == true || scroll?.isDecelerating == true
    }
    func attach(_ value: UIScrollView) {
        synchronizeConversation()
        guard scroll !== value else { layoutChanged(); return }
        detach()
        scroll = value
        restingTopInset = value.adjustedContentInset.top
        observations = [
            value.observe(\.contentSize, options: [.old, .new, .prior]) { [weak self] _, change in
                let old = change.oldValue, new = change.newValue, prior = change.isPrior
                MainActor.assumeIsolated { self?.contentSizeChanged(from: old, to: new, prior: prior) }
            },
            value.observe(\.bounds, options: [.old, .new]) { [weak self] _, change in
                guard change.oldValue?.size != change.newValue?.size else { return }
                MainActor.assumeIsolated { self?.layoutChanged() }
            },
            value.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.geometryChanged() }
            }
        ]
        if state.phase.isUserScrolling && !value.isTracking && !value.isDragging && !value.isDecelerating {
            phaseChanged(.idle)
        }
        // A card that opened or closed after this owner was made and before the
        // transcript was mounted had no onChange to tell it (B10). Only a change is
        // passed on, so a reader's own state is not reset by a card already known.
        if state.pickerIsOpen != store.selectionCardOpen { pickerChanged(open: store.selectionCardOpen) }
        layoutChanged()
        if hold.kind == .automatic || hold.kind == .reading { placeAnchor() }
    }
    func detach() {
        observations = []; scroll = nil; previousOffsetY = nil
        endClimb()
        pauseWrites()
        hold.moving = false
        if hold.kind == .confirm { take(state.followingNewest ? .newest : .reading) }
        readingBeganAt = .now
    }
    private func distance() -> Double {
        guard let scroll else { return 0 }
        return Double(bottom(of: scroll) - scroll.contentOffset.y)
    }
    private func bottom(of scroll: UIScrollView) -> CGFloat {
        max(-scroll.adjustedContentInset.top,
            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
    }
    private func update(_ next: TalkFollowState) {
        if next.followingNewest && (!state.followingNewest || next.phase == .idle) {
            if olderWanted || !olderAsked.isEmpty { endClimb() }
            if !state.followingNewest && hold.kind != .newest { take(.newest) }
        }
        if !next.followingNewest && hold.kind == .newest { take(.reading) }
        if next != state { state = next }
        if nearBottom != next.nearBottom { nearBottom = next.nearBottom }
        if store.followingNewest != state.followingNewest { store.followingNewest = state.followingNewest }
        if state.followingNewest, olderLanded { olderLanded = false }
    }
    func geometryChanged() {
        synchronizeConversation()
        guard scroll != nil else { return }
        // Attachment can precede safe-area settlement (531pt -> 0 in the pull
        // fixture). Cache the current ordinary inset before refresh owns it.
        if !historyReadActive, !store.loadingOlder, let scroll,
           scroll.refreshControl?.isRefreshing != true {
            restingTopInset = scroll.adjustedContentInset.top
        }
        let gap = distance(), y = scroll?.contentOffset.y, previous = previousOffsetY
        // Accessibility, scroll-to-top and programmatic moves need no gesture.
        // Once the reader leaves the row, its later resize says nothing about
        // the new viewport. Our own writes already set previousOffsetY.
        if hold.kind == .reading, let anchor = hold.anchor, let scroll,
           hold.beforeResize == nil, y != previous {
            hold.readingTrim = 0
            hold.readingTarget = nil
            if !anchor.frame.intersects(scroll.bounds) { take(.reading) }
        }
        let movedAway = scroll?.isDragging == true && gap > 2
            && (y ?? 0) < (previous ?? y ?? 0) - 0.5
        // Keep the last significant position so subpixel steps accumulate.
        // A stationary oscillation around that point does not build up distance.
        if !userIsScrolling || previous == nil || abs((y ?? 0) - (previous ?? 0)) > 0.5 {
            previousOffsetY = y
        }
        var next = state
        next.geometryChanged(distance: gap, movedAwayFromEnd: movedAway)
        update(next)
        if historyReadActive { placeAnchor() }
        queueRowPlacement()
        noteClimb(from: previous, to: y)
        requestOlderCheck()
    }
    /// Only the reader's own movement says which way they are going. Offsets this
    /// owner writes set previousOffsetY first, so they read as no movement, and
    /// the scroll view coming back from beyond either end is its own bounce.
    private func noteClimb(from previous: CGFloat?, to y: CGFloat?) {
        guard let previous, let y, let scroll, userIsScrolling, state.phase != .animating,
              previous >= -scroll.adjustedContentInset.top - 0.5, previous <= bottom(of: scroll) + 0.5 else { return }
        if y < previous - 0.5 {
            if let paused = olderPausedAt, gestures > paused {
                olderPausedAt = nil
                olderAsked = []
            }
            if hold.placement == .interruptible { take(.reading) }
            if withinReach(scroll) { olderWanted = true }
        } else if y > previous + 0.5 {
            olderWanted = false; olderAsked = []
        }
    }
    /// The top of the transcript is within `olderLookahead` viewports, both ends included.
    private func withinReach(_ scroll: UIScrollView) -> Bool {
        // At exactly two screens a notice can move the offset, but the reader
        // has not moved away. A gesture or the next page takes a fresh hold.
        scroll.contentOffset.y + scroll.adjustedContentInset.top - hold.readingTranslation
            <= scroll.bounds.height * Self.olderLookahead
    }
    func phaseChanged(_ phase: TalkFollowState.Phase) {
        let wasUserScrolling = state.phase.isUserScrolling
        let beganGesture = (phase == .tracking || phase == .dragging)
            && (state.phase == .idle || state.phase == .animating || state.phase == .decelerating)
        if beganGesture {
            if historyReadActive && (!hold.restoring || hold.waiting) {
                hold.followsGesture = true
            } else if hold.kind == .row || hold.kind == .confirm || historyReadActive ||
                        (hold.kind == .reading && hold.anchorID != nil) {
                take(state.followingNewest ? .newest : .reading)
            }
            gestures += 1
            previousOffsetY = scroll?.contentOffset.y
            readingBeganAt = .now
        }
        var next = state
        next.phaseChanged(phase, distance: distance())
        // A short transcript is still at the end while the button is loading.
        // Touching and lifting without dragging is not a return to newest.
        if state.phase == .tracking, phase == .idle, historyReadActive, hold.followsGesture {
            next.readOlder()
        }
        update(next)
        if phase.isUserScrolling { cancelFollow() }
        else if phase == .idle {
            resumeHistoryRestoration()
            queueRowPlacement()
            requestFollow(animated: wasUserScrolling)
            requestOlderCheck()
            settleReading()
        }
    }
    // During a drag the visible set is just a hint. Choose one real message at
    // rest and keep measuring that same message through subsequent layout changes.
    // Replacing it with the newly visible set during a resize would lose the delta.
    @ObservationIgnored private var visible: (page: Int, ids: [String])?
    func visibleRowsChanged(_ ids: [String], in layout: Layout) {
        guard layout == self.layout else { return }
        visible = (layout.page, ids)
        settleReading()
    }
    // SwiftUI can report idle one main turn before the native tracking flags
    // clear. Retry only for this attachment and placement, never poll a finger.
    private func retryAfterIdle(_ remaining: Int, _ retry: @escaping @MainActor (TalkScrollCoordinator, Int) -> Void) {
        guard state.phase == .idle, remaining > 0, !hold.queued else { return }
        hold.queued = true
        DispatchQueue.main.async { [weak self, owner = hold, version = attachment] in
            guard let self, self.owns(owner), self.attachment == version else { return }
            owner.queued = false
            retry(self, remaining - 1)
        }
    }
    private func settleReading(nativeRetries: Int = 2) {
        guard let scroll, state.phase == .idle, !state.followingNewest,
              !hold.waiting, flight == nil, !olderWanted || store.atStart || store.snapshot == nil,
              hold.kind == .automatic || (hold.kind == .reading && hold.anchor == nil),
              let visible, visible.page == store.olderRevision, !visible.ids.isEmpty else { return }
        guard !userIsScrolling else {
            retryAfterIdle(nativeRetries) { $0.settleReading(nativeRetries: $1) }
            return
        }
        let ids = Set(visible.ids)
        guard let row = store.rows.first(where: {
            if case .event = $0.kind { return ids.contains($0.id) }
            return false
        }) else { return }
        if hold.kind == .automatic { take(.reading, anchorID: row.id) }
        else if hold.anchorID != row.id { selectAnchor(row.id) }
        if let value = historyFrames[row.id], value.layout.page == store.olderRevision {
            captureReading(value, in: scroll)
        }
    }
    private func captureReading(_ value: Measurement, in scroll: UIScrollView) {
        guard let id = hold.anchorID, value.frame.intersects(scroll.bounds) else { return }
        hold.anchor = Anchor(id: id, frame: value.frame, showsHeader: value.showsHeader,
                             page: value.layout.page)
    }
    func pickerChanged(open: Bool) {
        // With no viewport the distance is unknown. On attachment compare the
        // store's actual card state and resume only at the measured end.
        guard open || scroll != nil else { return }
        var next = state
        next.pickerChanged(open: open, distance: distance())
        update(next)
        if !open { requestFollow() }
    }
    /// The answer box asks for its confirm button a moment after it gets the keyboard.
    /// A reader who began reading since then keeps their place (B19).
    func allowsReveal(askedAt: ContinuousClock.Instant?) -> Bool {
        guard scroll?.window != nil, !userIsScrolling else { return false }
        guard let askedAt, let began = readingBeganAt else { return true }
        return began <= askedAt
    }
    func readOlder() { beginReading(target: nil) }
    private func beginReading(target: String?) {
        synchronizeConversation()
        readingBeganAt = .now
        endClimb()
        take(target == nil ? .reading : .row, target: target)
        var next = state; next.readOlder(); update(next)
    }
    func followNewest(animated: Bool = true) {
        readingBeganAt = .now
        endClimb()
        take(.newest)
        var next = state; next.followNewest(); update(next)
        requestFollow(animated: animated)
    }
    /// Let the proxy finish its animation before resolving the selected row
    /// against the native viewport. The completion cannot reclaim a later gesture.
    func alignRowTop(_ id: String, moving: Bool = false) {
        forgetUnreportedFrames()
        // Re-selecting a continuously reported row does not cause SwiftUI
        // to measure it again. Retain it through a single handoff.
        beginReading(target: id)
        hold.moving = moving
        if !moving { queueRowPlacement() }
    }
    func cancelReveal() {
        readingBeganAt = .now
        if hold.kind == .confirm { take(state.followingNewest ? .newest : .reading) }
    }
    func beginReveal() {
        synchronizeConversation()
        endClimb()
        take(.confirm).moving = true
        // A removed view may never report animation completion. Allow the
        // configured animation and a short grace period before resuming.
        limitWait(to: .seconds(motion.values.talkEventSeconds + 0.5)) { coordinator, owner in
            coordinator.didMove(owner.id)
        }
    }
    private func limitWait(to duration: Duration,
                           expired: @escaping @MainActor (TalkScrollCoordinator, Hold) -> Void) {
        hold.deadline?.cancel()
        hold.deadline = Task { @MainActor [weak self, weak owner = hold] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, let owner, !Task.isCancelled, self.owns(owner) else { return }
            owner.deadline = nil
            expired(self, owner)
        }
    }
    private func waitForPageFrame() {
        guard hold.anchor?.page != store.olderRevision else { return }
        hold.placement = .waiting
        limitWait(to: .seconds(2)) { coordinator, owner in
            // Elapsed time proves nothing about the layout. Let the next
            // intent supersede this wait, without placing or paging on a timer.
            guard owner.waiting else { return }
            coordinator.olderWanted = false
            owner.placement = .interruptible
        }
    }
    func didMove(_ operation: UUID) {
        guard hold.id == operation, owns(hold), hold.moving else { return }
        hold.moving = false
        if hold.kind == .confirm {
            if state.followingNewest { followNewest(animated: false) }
            else { take(.reading) }
        } else { queueRowPlacement() }
    }
    /// Include the page in the geometry value. Even if the frame is unchanged,
    /// SwiftUI now acknowledges the new layout. No timeout can stand in for it.
    func rowContentFrameChanged(id: String, measurement: Measurement) {
        synchronizeConversation()
        guard measurement.layout == layout, measurement.frame.minY.isFinite, measurement.frame.maxY.isFinite else { return }
        if let first = firstRequestedSample[id], measurement.sample < first { return }
        if let current = historyFrames[id], current.layout == measurement.layout,
           current.sample > measurement.sample { return }
        #if DEBUG
        if let sampleRow, id == sampleRow.id { sampleRow.record(measurement.frame) }
        #endif
        historyFrames[id] = measurement
        if historyReadActive {
            if hold.anchor == nil, !hold.restoring, hold.page == store.olderRevision {
                captureHistoryAnchor(id: id, measured: measurement)
            } else if let key = hold.anchor?.eventKey, hold.anchorID != id,
                      let row = store.rows.first(where: { $0.id == id }), case .tools(let tools) = row.kind,
                      tools.contains(where: { $0.stableKey == key }) {
                hold.anchor?.id = id
                selectAnchor(id)
            }
        }
        if id == hold.anchorID {
            if hold.kind == .reading && hold.anchor == nil, let scroll { captureReading(measurement, in: scroll) }
            else { placeAnchor() }
        }
        if id == rowTargetID { queueRowPlacement() }
        requestOlderCheck()
    }
    private func captureHistoryAnchor(id: String, measured: Measurement, onScreen: Bool = true) {
        guard let scroll, let gap = hold.gap, let row = store.rows.first(where: { $0.id == id }) else { return }
        let frame = measured.frame
        guard !onScreen || (frame.maxY > gap.offset && frame.minY < gap.offset + scroll.bounds.height) else { return }
        let key: String?
        switch row.kind {
        case .event: key = nil
        case .tools(let events): key = events.first?.stableKey
        case .day: return
        }
        hold.anchor = Anchor(id: id, frame: frame, showsHeader: measured.showsHeader,
                             page: measured.layout.page, eventKey: key, offset: gap.offset)
        selectAnchor(id)
    }
    private func placeAnchor(nativeRetries: Int = 2) {
        guard owns(hold), !state.followingNewest, let scroll, var anchor = hold.anchor,
              let measured = historyFrames[anchor.id], measured.layout.conversation == hold.conversation,
              measured.layout.page == store.olderRevision else { return }
        if hold.kind == .automatic || hold.followsGesture {
            guard measured.layout.page > hold.page else { return }
            let previous = anchor.frame
            let delta = anchor.advance(to: measured)
            hold.anchor = anchor
            hold.placed()
            if hold.followsGesture {
                // Even a row below a long notice measures the manual prepend.
                // Hand off before the synchronous contentOffset observation.
                olderLanded = true
                take(.reading)
            } else if previous.minY > scroll.contentOffset.y + scroll.bounds.height {
                // A later resize of an automatic anchor below the reader
                // no longer represents the lines they can see.
                take(.reading)
                return
            }
            guard abs(delta) > 0.5 else { return }
            var y = scroll.contentOffset.y + delta
            if !userIsScrolling { y = max(-scroll.adjustedContentInset.top, y) }
            if hold.kind == .automatic { olderHolds += 1 }
            previousOffsetY = y
            // Setting the property keeps UIKit's velocity through a fling.
            scroll.contentOffset = CGPoint(x: scroll.contentOffset.x, y: y)
            return
        }
        if hold.kind == .reading {
            // A mark chosen during a read can already be at rest before the
            // outstanding page lands. Preserve its actual on-screen position.
            let markLanding = hold.target == anchor.id && anchor.page + 1 == measured.layout.page
            guard !userIsScrolling, state.phase == .idle,
                  anchor.page == measured.layout.page || markLanding else { return }
            var delta = anchor.advance(to: measured)
            hold.anchor = anchor
            if delta < 0 { delta += min(-delta, hold.readingTrim) }
            hold.readingTrim = 0
            hold.readingTarget = nil
            guard abs(delta) > 0.5 else { return }
            // As with an automatic prepend, the new frame can precede UIKit's
            // new content size. Its old bottom cannot constrain this translation.
            let before = scroll.contentOffset.y
            // Use the offset UIKit accepted, including rounding to the pixel grid.
            if writeOffset(max(-restingTopInset, before + delta), in: scroll), olderWanted {
                hold.readingTranslation += scroll.contentOffset.y - before
            }
            // Equal growth above and shrinkage below need not change contentSize.
            // Give this layout its size update, then check even without a KVO callback.
            if scroll.contentOffset.y > bottom(of: scroll) {
                hold.readingTarget = (scroll.contentOffset.y, store.revision)
                DispatchQueue.main.async { [weak self, owner = hold, version = attachment] in
                    guard let self, self.owns(owner), self.attachment == version else { return }
                    self.resolveReadingBottom()
                }
            }
            return
        }
        // SwiftUI may render the joined page before loadOlder resumes its caller.
        // The matching page measurement already proves that the prepend committed.
        guard historyReadActive, hold.restoring || measured.layout.page == hold.page + 1,
              !state.phase.isUserScrolling else { return }
        if userIsScrolling {
            retryAfterIdle(nativeRetries) { $0.placeAnchor(nativeRetries: $1) }
            return
        }
        _ = anchor.advance(to: measured)
        hold.anchor = anchor
        hold.placed()
        if let y = anchor.offset { writeOffset(max(-restingTopInset, min(y, bottom(of: scroll))), in: scroll) }
    }
    private func queueRowPlacement() {
        guard hold.kind == .row, let id = rowTargetID, !hold.moving, !hold.queued, state.phase != .animating,
              historyFrames[id]?.layout.page == store.olderRevision else { return }
        hold.queued = true
        DispatchQueue.main.async { [weak self, owner = hold, version = attachment] in
            guard let self, self.owns(owner), self.attachment == version else { return }
            owner.queued = false
            guard !self.userIsScrolling, self.state.phase != .animating, let scroll = self.scroll, scroll.window != nil,
                  scroll.bounds.height > 0, scroll.contentSize.height > 0,
                  let value = self.historyFrames[id], value.layout.conversation == owner.conversation,
                  value.layout.page == self.store.olderRevision else { return }
            // Align once. A mark near the end may be below the top because
            // there isn't enough content. Streaming output must not drag it up.
            let y = max(-scroll.adjustedContentInset.top, min(value.frame.minY, self.bottom(of: scroll)))
            guard value.frame.minY < y + scroll.bounds.height else { return } // size has yet to arrive
            let reading = self.take(.reading, target: id)
            // UIKit can report a different first visible row inside the
            // setter. Bind this frame to its own ID before that callback.
            self.selectAnchor(id)
            reading.anchor = Anchor(id: id, frame: value.frame, showsHeader: value.showsHeader,
                                    page: value.layout.page)
            self.writeOffset(y, in: scroll)
        }
    }
    private func contentSizeChanged(from old: CGSize?, to new: CGSize?, prior: Bool) {
        guard let scroll else { return }
        // UIKit can clamp the offset inside the setter, before the size callback.
        if prior {
            if hold.kind == .reading, hold.anchor != nil, state.phase == .idle, !userIsScrolling {
                hold.beforeResize = scroll.contentOffset.y
            }
            return
        }
        let owner = hold
        defer { owner.beforeResize = nil }
        guard old != new else { return }
        let target = owner.readingTarget
        owner.readingTarget = nil
        layoutChanged()
        guard owns(owner), let before = owner.beforeResize, let old, let new else { return }
        let shrink = old.height - new.height
        if shrink > 0 {
            owner.readingTrim += min(shrink, max(0, before - scroll.contentOffset.y))
            return
        }
        owner.readingTrim = 0
        // The queued bottom check may already have clipped this translation.
        // Only the next resize can finish it, never a later output revision.
        guard shrink < 0, let target, target.revision == store.revision,
              state.phase == .idle, before < target.y else { return }
        let y = min(target.y, bottom(of: scroll))
        if y > scroll.contentOffset.y { writeOffset(y, in: scroll) }
    }
    private func resolveReadingBottom() {
        guard hold.kind == .reading, state.phase == .idle, !userIsScrolling,
              let scroll, scroll.bounds.height > 0, scroll.contentSize.height > 0 else { return }
        let limit = bottom(of: scroll)
        if scroll.contentOffset.y > limit { writeOffset(limit, in: scroll) }
    }
    func layoutChanged() {
        geometryChanged()
        resolveReadingBottom()
        resumeHistoryRestoration()
        // Resolved size changes must follow before this layout paints. A queued
        // revision request then sees the same target and does nothing twice.
        if link == nil && !pendingAnimation {
            guard state.allowsFollowing, store.freshStart == nil else { return }
            follows += 1
            applyFollow(animated: false)
        } else { requestFollow() }
    }
    enum ManualSource { case button, pull }

    @discardableResult func loadHistory(_ source: ManualSource) async -> TalkOlderOutcome {
        synchronizeConversation()
        // Refreshable can fire on release, after an automatic request already
        // failed or stalled under the same finger. A button is an explicit retry.
        guard canReadManually, source == .button || automaticGesture != gestures else { return .notStarted }
        beginHistoryRead()
        let owner = hold
        owner.source = source
        flight = owner
        let result = await store.loadOlder()
        completePage(result, owner: owner)
        return result
    }
    func beginHistoryRead() {
        synchronizeConversation()
        guard flight == nil, hold.placement != .waiting else { return }
        forgetUnreportedFrames()
        readingBeganAt = .now
        endClimb()
        take(.manual)
        var next = state; next.readOlder(); update(next)
        rememberGapToEnd()
        guard let scroll, let gap = hold.gap else { return }
        let sorted = historyFrames.filter { $0.value.layout.page == store.olderRevision }
            .sorted { $0.value.frame.minY < $1.value.frame.minY }
        for (id, value) in sorted {
            if value.frame.maxY <= gap.offset { continue }
            // A long notice can fill the screen. The first row below it measures
            // what was added above, even when new output also lands at the end.
            captureHistoryAnchor(id: id, measured: value, onScreen: value.frame.minY < gap.offset + scroll.bounds.height)
            if historyAnchorID != nil { break }
        }
    }
    func rememberGapToEnd() {
        guard flight == nil, !state.followingNewest, let scroll else { return }
        if hold.kind == .reading { take(.manual) }
        guard historyReadActive, hold.anchor == nil, !hold.restoring else { return }
        hold.gap = Gap(offset: max(-restingTopInset, scroll.contentOffset.y), height: scroll.contentSize.height)
    }
    func restoreGapToEnd() {
        guard owns(hold), historyReadActive, !hold.restoring, !state.followingNewest else { return }
        hold.restoring = true
        if hold.anchor != nil {
            waitForPageFrame()
            placeAnchor()
        } else {
            hold.gap?.tail = TalkTimeline.maxCursor(store.events)
            resumeHistoryRestoration()
        }
    }
    private func resumeHistoryRestoration() {
        guard historyReadActive, hold.restoring else { return }
        if hold.anchor != nil { placeAnchor(); return }
        guard hold.gap != nil, hold.retry == nil else { return }
        keepGapToEnd(repeats: 4)
    }
    private func keepGapToEnd(repeats: Int) {
        guard owns(hold), historyReadActive, var gap = hold.gap else { return }
        if gap.placed, let tail = gap.tail, TalkTimeline.maxCursor(store.events) > tail {
            take(.reading)
            return
        }
        guard !state.followingNewest, !userIsScrolling, let scroll, scroll.contentSize.height > 0 else { return }
        if hold.followsGesture {
            // Without a measured row, defer the height correction through
            // momentum, but keep all movement since the tap or pull.
            let delta = scroll.contentSize.height - gap.height
            if abs(delta) > 0.5 {
                let y = max(-restingTopInset, scroll.contentOffset.y) + delta
                take(.reading)
                writeOffset(max(-restingTopInset, y), in: scroll)
                requestOlderCheck()
                return
            }
        } else if writeOffset(max(-scroll.adjustedContentInset.top, scroll.contentSize.height - gap.distance), in: scroll) {
            gap.placed = true
            hold.gap = gap
        }
        guard repeats > 0 else { hold.gap = nil; return }
        hold.retry = Task { @MainActor [weak self, weak owner = hold, version = attachment] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, let owner, self.owns(owner), self.attachment == version else { return }
            owner.retry = nil
            self.keepGapToEnd(repeats: repeats - 1)
        }
    }
    /// Coalesced onto the next main turn; the decision itself is in considerOlder.
    func requestOlderCheck() {
        guard olderWanted, !olderCheckQueued, flight == nil, olderPausedAt == nil,
              !state.followingNewest else { return }
        olderCheckQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.olderCheckQueued = false
            self.considerOlder()
        }
    }
    /// Ask for the next older page while the reader is on the way up (see
    /// olderWanted) and the top of the transcript is within two viewports. A jump
    /// to a mark, a movement toward the newest and a touch that does not move are
    /// not on the way up.
    private func considerOlder() {
        synchronizeConversation()
        guard olderWanted, flight == nil, olderPausedAt == nil, !historyReadActive, !state.followingNewest,
              state.phase != .animating, let scroll, scroll.window != nil, scroll.bounds.height > 0 else { return }
        guard withinReach(scroll), !store.atStart else { endClimb(); settleReading(); return }
        // A refresh holding the room, or a cursor still to come, keeps the climb:
        // the gate's observation asks again when the page can be had.
        guard store.freshStart == nil, store.snapshot?.source == "transcript", store.canLoadOlder,
              !TalkScrollStubFixture.olderByHand, let before = store.nextBefore else { return }
        guard !hold.waiting else { return }
        let leads = Self.leads(of: store.rows)
        var anchor: Anchor?
        if let id = leads.message ?? leads.dayID {
            guard let value = historyFrames[id], value.layout.page == store.olderRevision else { return }
            anchor = Anchor(id: id, frame: value.frame, showsHeader: value.showsHeader,
                            page: value.layout.page, day: leads.message == nil ? leads.day : nil)
        }
        let owner = take(.automatic)
        owner.anchor = anchor
        selectAnchor(anchor?.id)
        automaticGesture = gestures
        olderAutoRequests += 1
        olderAsked.insert(before)
        let page = AutomaticPage(before: before, epoch: olderEpoch, drawn: owner.anchorID.map(drawnAbove) ?? [])
        flight = owner
        Task.immediate { @MainActor [weak self, store = self.store] in
            let outcome = await store.loadOlder()
            self?.completePage(outcome, owner: owner, page: page)
        }
    }
    private struct AutomaticPage {
        let before: String
        let epoch: Int
        let drawn: [Drawn]
    }
    // A layout can release the old row before the awaiting task resumes.
    // Its cursor still belongs to this climb even if its placement is over.
    private func finishRequest(_ page: AutomaticPage, outcome: TalkOlderOutcome) {
        if outcome == .notStarted { olderAutoRequests -= 1 }
        guard page.epoch == olderEpoch else { return }
        switch outcome {
        case .notStarted: olderAsked.remove(page.before)
        case .failed: pauseOlder()
        case .replaced:
            endClimb()
            // A stand-in can send us back to the same live boundary. Like
            // any stalled page, wait for a new upward gesture before retrying.
            if store.nextBefore == page.before || store.olderError != nil { pauseOlder() }
        case .joined:
            if store.atStart { endClimb(); return }
            guard let next = store.nextBefore, next != page.before, !olderAsked.contains(next) else {
                pauseOlder(); return
            }
        }
    }
    /// Finish the accepted request even off screen. Only its current owner may
    /// restore a position. A newer climb can ask again once the slot is free.
    private func completePage(_ outcome: TalkOlderOutcome, owner: Hold, page: AutomaticPage? = nil) {
        guard flight === owner else { return }
        flight = nil
        synchronizeConversation()
        defer { requestOlderCheck() }
        if let page { finishRequest(page, outcome: outcome) }
        guard owns(owner) else {
            // The superseding gesture may reuse an unchanged lead after a
            // tools-only page, but none of the former owner's placement rights.
            if case .joined = outcome, owner.conversation == hold.conversation,
               let id = owner.anchorID, var value = historyFrames[id], value.layout.page == owner.page,
               drawnAbove(id) == page?.drawn {
                value.layout = layout
                historyFrames[id] = value
            }
            return
        }
        if owner.kind == .manual {
            switch outcome {
            case .joined: restoreGapToEnd()
            case .failed, .notStarted, .replaced:
                // A gesture, jump or replacement that took over already failed
                // the ownership check. Restore only this request's prior intent.
                if owner.wasFollowing && !owner.followsGesture { followNewest(animated: false) }
                else { take(.reading) }
            }
            return
        }
        guard let page else { return }
        switch outcome {
        case .notStarted, .failed, .replaced:
            take(.reading)
        case .joined:
            olderLanded = true
            // A day label's row ID includes the first event's key. Prepending
            // an invisible tool on that day can change the ID without moving it.
            if let day = owner.anchor?.day, let current = store.rows.first(where: {
                if case .day(let date) = $0.kind { return date == day }
                return false
            }), current.id != owner.anchorID {
                selectAnchor(current.id)
                owner.anchor?.id = current.id
            }
            if let id = owner.anchorID {
                if drawnAbove(id) != page.drawn {
                    waitForPageFrame()
                    placeAnchor()
                } else if var previous = historyFrames[id], previous.layout.page == owner.page {
                    // A page with no drawn change needs no second measurement.
                    previous.layout = layout
                    historyFrames[id] = previous
                    owner.anchor?.page = store.olderRevision
                }
            }
            forgetUnreportedFrames()
        }
    }
    /// The rows the transcript measures besides the ones this owner names: the first
    /// row after the day separators and the first message (see TalkTranscriptView).
    struct Leads: Equatable {
        var first: String?
        var message: String?
        var dayID: String?
        var day: Date?
        var dateOnly: String? { message == nil ? dayID : nil }
    }
    static func leads(of rows: [TalkTimeline.Row]) -> Leads {
        var leads = Leads()
        for row in rows {
            if case .day(let date) = row.kind {
                if leads.dayID == nil { leads.dayID = row.id; leads.day = date }
                continue
            }
            if leads.first == nil { leads.first = row.id }
            if case .event = row.kind { leads.message = row.id; break }
        }
        return leads
    }
    // A request can coincide with a lead today and still need measuring
    // after the next prepend. Remember it even when the union is unchanged.
    private struct FrameRequest: Equatable {
        var id: String?
        var toolKey: String?
    }
    @ObservationIgnored private var frameRequest = FrameRequest()
    // Requests can change several times between row passes. Keep the actual
    // reporters and their sample floors through those intermediate requests.
    @ObservationIgnored private var renderedIDs: Set<String>?
    @ObservationIgnored private var firstRequestedSample: [String: UInt64] = [:]

    private func selectAnchor(_ id: String?) {
        hold.anchorID = id
        let next = FrameRequest(id: id ?? hold.target, toolKey: hold.kind == .manual ? hold.anchor?.eventKey : nil)
        guard next != frameRequest else { return }
        let rows = store.rows
        let previous = reportingIDs(of: rows, for: frameRequest)
        if next.id != frameRequest.id {
            let reporting = renderedIDs ?? previous
            if let old = frameRequest.id, !reporting.contains(old) { firstRequestedSample[old] = nil }
            // A row returning from a spacer may still have an action in
            // flight from its last appearance. Continuous reporters can be reused.
            if let id = next.id, !reporting.contains(id) {
                firstRequestedSample[id] = Measurement.nextSample
                historyFrames[id] = nil
            }
        }
        if previous == reportingIDs(of: rows, for: next) {
            frameRequest = next
        } else {
            withMutation(keyPath: \.frameRequest) { frameRequest = next }
        }
    }
    /// The list observes just the requested IDs. Changes to the owner,
    /// animation, page request or placement do not invalidate the list.
    func reportingIDs(of rows: [TalkTimeline.Row]) -> Set<String> {
        #if DEBUG
        // TalkTranscriptRows asks once per body, even without the launch probe.
        reportingPasses += 1
        #endif
        access(keyPath: \.frameRequest)
        let ids = reportingIDs(of: rows, for: frameRequest)
        if ids != renderedIDs {
            renderedIDs = ids
            firstRequestedSample = firstRequestedSample.filter { ids.contains($0.key) }
        }
        return ids
    }
    private func reportingIDs(of rows: [TalkTimeline.Row], for request: FrameRequest) -> Set<String> {
        let leads = Self.leads(of: rows)
        var ids = Set([leads.first, leads.message, leads.dateOnly, request.id].compactMap { $0 })
        // Prepending tools may rename their group.
        if let key = request.toolKey {
            for row in rows {
                if case .tools(let tools) = row.kind, tools.contains(where: { $0.stableKey == key }) {
                    ids.insert(row.id)
                }
            }
        }
        if TalkLaunch.measuring, TalkScrollStubFixture.active {
            for row in rows where TalkTranscriptView.measuresForProbe(row, rows: rows) { ids.insert(row.id) }
        }
        #if DEBUG
        if let sampleRow { ids.insert(sampleRow.id) }
        #endif
        return ids
    }
    /// A row that is no longer measured keeps the place it had before later pages
    /// landed above it; the button's anchor is chosen from these frames, so only
    /// rows still reporting keep one (and the table does not grow with the climb).
    @ObservationIgnored private(set) var pruneVisits = 0
    private func forgetUnreportedFrames() {
        pruneVisits = 0
        guard !historyFrames.isEmpty else { return }
        let leads = Self.leads(of: store.rows)
        let kept = Set([leads.first, leads.message, leads.dateOnly, hold.anchorID, rowTargetID]
            .compactMap { $0 })
        historyFrames = historyFrames.filter { id, _ in
            pruneVisits += 1
            if kept.contains(id) || renderedIDs?.contains(id) == true { return true }
            guard TalkLaunch.measuring, TalkScrollStubFixture.active else { return false }
            return id == store.rows.last?.id || TalkTranscriptMetrics.isMarker(id)
        }
    }
    /// The rows drawn above `id`: messages and day separators (tool turns draw nothing).
    private enum Drawn: Equatable { case day(Date), message(String) }
    private func drawnAbove(_ id: String) -> [Drawn] {
        var visible: [Drawn] = []
        for row in store.rows {
            if row.id == id { break }
            switch row.kind {
            case .day(let date): visible.append(.day(date))
            case .event: visible.append(.message(row.id))
            case .tools: break
            }
        }
        return visible
    }
    private func pauseOlder() { olderPausedAt = gestures; olderWanted = false }
    /// The climb is over: nothing asked for before now carries it on.
    private func endClimb() { olderWanted = false; olderAsked = []; olderEpoch += 1 }
    /// Coalesce revision/layout notifications; late size changes ask again only
    /// when the resolved bottom really moved. No timed retry loop can outlive a drag.
    func requestFollow(animated: Bool = false) {
        enqueueFollow(animated: animated, nativeRetries: 1)
    }
    private func enqueueFollow(animated: Bool, nativeRetries: Int) {
        guard hold.kind == .newest, owns(hold), state.allowsFollowing, store.freshStart == nil else { return }
        follows += 1
        guard link == nil else { return } // An explicit return already follows its live target.
        pendingAnimation = pendingAnimation || animated
        guard !scheduled else { return }
        scheduled = true
        let expected = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == expected else { return }
            self.scheduled = false
            let animate = self.pendingAnimation; self.pendingAnimation = false
            self.applyFollow(animated: animate, nativeRetries: nativeRetries)
        }
    }
    private func applyFollow(animated: Bool, nativeRetries: Int = 1) {
        guard hold.kind == .newest, owns(hold), state.allowsFollowing, store.freshStart == nil,
              let scroll, scroll.bounds.height > 0, scroll.contentSize.height > 0 else { return }
        guard !userIsScrolling else {
            // SwiftUI can report idle one main turn before UIKit clears its touch
            // flags. Preserve that return once; never poll a held finger.
            if state.phase == .idle && nativeRetries > 0 {
                enqueueFollow(animated: animated, nativeRetries: nativeRetries - 1)
            }
            return
        }
        let target = bottom(of: scroll)
        guard abs(scroll.contentOffset.y - target) > 0.5 else { return }
        if animated && !motion.reduceMotion && !UIAccessibility.isReduceMotionEnabled,
           motion.values.talkFollowSeconds > 0 {
            animationMoved = false
            animationStart = CACurrentMediaTime(); animationY = scroll.contentOffset.y
            animationDuration = motion.values.talkFollowSeconds
            let display = CADisplayLink(target: self, selector: #selector(animateFollow))
            display.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link = display; display.add(to: .main, forMode: .common)
        } else if writeOffset(target, in: scroll) { moves += 1 }
    }
    @objc private func animateFollow() {
        guard hold.kind == .newest, owns(hold), state.allowsFollowing, !userIsScrolling, store.freshStart == nil,
              let scroll else { cancelFollow(); return }
        let fraction = min(1, (CACurrentMediaTime() - animationStart) / animationDuration)
        // Monotone ease-out: a moving target never starts a second animation.
        let eased = Self.followProgress(fraction)
        if writeOffset(animationY + (bottom(of: scroll) - animationY) * CGFloat(eased), in: scroll), !animationMoved {
            animationMoved = true; moves += 1
        }
        if fraction >= 1 { link?.invalidate(); link = nil }
    }
    static func followProgress(_ fraction: Double) -> Double {
        let time = min(1, max(0, fraction))
        if time == 0 || time == 1 { return time }
        // Standard ease-out P1=(0,0), P2=(0.58,1). Solve x(u)=time
        // before evaluating y(u); elapsed time is not the Bezier parameter.
        var lower = 0.0, upper = 1.0
        for _ in 0..<28 {
            let u = (lower + upper) / 2
            let x = 3 * 0.58 * (1 - u) * u * u + u * u * u
            if x < time { lower = u } else { upper = u }
        }
        let u = (lower + upper) / 2
        return 3 * (1 - u) * u * u + u * u * u
    }
    @discardableResult private func writeOffset(_ y: CGFloat, in scroll: UIScrollView) -> Bool {
        guard !userIsScrolling else { return false }
        guard abs(scroll.contentOffset.y - y) > 0.5 else { return false }
        previousOffsetY = y // This owner's move, not the reader's (see noteClimb).
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
        geometryChanged()
        return true
    }
    private func cancelFollow() {
        generation += 1; scheduled = false; pendingAnimation = false
        link?.invalidate(); link = nil
    }
}
