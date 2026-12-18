import Foundation

/// The reader's intent, independent of content growth and scroll-view APIs.
struct TalkFollowState: Equatable {
    enum Phase: Equatable {
        case idle, tracking, dragging, decelerating, animating
        var isUserScrolling: Bool { self == .tracking || self == .dragging || self == .decelerating }
    }
    private(set) var followingNewest = true
    private(set) var nearBottom = true
    private(set) var phase = Phase.idle
    private var pickerOpen = false
    private var pickerPaused = false
    // Keep an actual return through new output during release, until a finger reversal.
    private var pickerLeftEnd = false
    private var pickerReturnedToEnd = false
    private var resumeAfterPickerLayout = false
    // A history request can start under the finger. Finishing that same pull
    // must preserve its anchor; only a subsequent gesture may rearm at rest.
    private var requiresNewGesture = false
    // Keep an explicit return through the current gesture or momentum.
    private var explicitReturnPending = false
    var allowsFollowing: Bool { followingNewest && !phase.isUserScrolling }
    var pickerIsOpen: Bool { pickerOpen }

    mutating func geometryChanged(distance: Double, movedAwayFromEnd: Bool = false) {
        nearBottom = distance <= 80
        if resumeAfterPickerLayout && !requiresNewGesture && phase == .idle && nearBottom {
            followingNewest = true; resumeAfterPickerLayout = false
        }
        if (phase == .dragging || phase == .decelerating) && !explicitReturnPending {
            if distance > 24 { followingNewest = false }
            if pickerOpen {
                followingNewest = false; pickerPaused = true
                if distance > 2 { pickerLeftEnd = true }
                if pickerLeftEnd && distance <= 2 { pickerReturnedToEnd = true }
                if movedAwayFromEnd && distance > 2 { pickerReturnedToEnd = false }
            }
        }
    }
    mutating func phaseChanged(_ phase: Phase, distance: Double) {
        let beganGesture = (phase == .tracking || phase == .dragging)
            && (self.phase == .idle || self.phase == .animating || self.phase == .decelerating)
        if beganGesture {
            requiresNewGesture = false; explicitReturnPending = false
            pickerReturnedToEnd = false
        }
        if self.phase == .tracking && phase == .dragging { explicitReturnPending = false }
        self.phase = phase
        if phase == .idle { explicitReturnPending = false }
        if phase.isUserScrolling && !pickerOpen { resumeAfterPickerLayout = false }
        geometryChanged(distance: distance)
        if phase == .idle && (nearBottom || pickerReturnedToEnd) && !requiresNewGesture
            && (!pickerPaused || distance <= 2 || pickerReturnedToEnd) {
            followingNewest = true; pickerPaused = false
            pickerLeftEnd = false; pickerReturnedToEnd = false
        }
    }
    mutating func pickerChanged(open: Bool, distance: Double) {
        pickerOpen = open
        pickerLeftEnd = false; pickerReturnedToEnd = false
        resumeAfterPickerLayout = !open
        if !open {
            pickerPaused = false
            requiresNewGesture = false
            geometryChanged(distance: distance)
            if phase == .idle && nearBottom && !requiresNewGesture { followingNewest = true }
        }
    }
    mutating func readOlder() {
        followingNewest = false; resumeAfterPickerLayout = false; requiresNewGesture = true
        pickerReturnedToEnd = false
        explicitReturnPending = false
    }
    mutating func followNewest() {
        followingNewest = true; pickerPaused = false; resumeAfterPickerLayout = false; requiresNewGesture = false
        pickerLeftEnd = false; pickerReturnedToEnd = false
        explicitReturnPending = phase.isUserScrolling
    }
}

/// The store sees each join, even when SwiftUI coalesces several revisions.
/// Saved and older pages move the high-water mark without contributing to
/// arrivals. An empty transcript has no high-water mark: zero is a real cursor.
struct TalkArrivals: Equatable {
    enum Origin { case existing, newest }

    private(set) var total = 0
    private(set) var maximumCursor: Int?
    private var conversation: Int?

    mutating func record(_ history: TalkTimeline.History, from origin: Origin, conversation: Int) {
        // A complete reread can temporarily shorten the transcript. Only a
        // different conversation can make previously seen cursors new again.
        if self.conversation != conversation {
            self.conversation = conversation
            maximumCursor = nil
        }
        let after = maximumCursor
        guard let newest = history.maximumCursor, newest > (after ?? -1) else { return }
        maximumCursor = newest
        guard origin == .newest else { return }
        // Count the normalized tail once. Overlapping windows, edits and
        // rows without a cursor must not count as fresh lines.
        for event in history.events(after: after ?? -1) where event.cursor != nil {
            total += 1
        }
    }
}

/// Each mounted transcript compares the cumulative arrivals with its own
/// first visible history. Only discarding a displayed disk copy resets it.
struct TalkUnreadCursor: Equatable {
    private var generation: Int?
    private var seen = 0
    var started: Bool { generation != nil }

    mutating func added(_ arrivals: TalkArrivals, generation current: Int, history: Bool) -> Int {
        if generation != current { generation = nil }
        guard history else { return 0 }
        let added = started ? arrivals.total - seen : 0
        generation = current
        seen = arrivals.total
        return added
    }
}
