import Foundation
import CoreGraphics
import Observation

enum DeskImageScale: String, Hashable, Sendable { case native, two = "2" }
struct DeskImageSlot: Hashable, Sendable {
    var tabID: String
    var scale: DeskImageScale
}
struct DeskImageKey: Hashable, Sendable {
    var tabID: String
    var revision: String
    var scale: DeskImageScale
    var slot: DeskImageSlot { DeskImageSlot(tabID: tabID, scale: scale) }
}
struct DeskCapturedImage: Sendable {
    let image: CGImage
    let revision: String
    let scale: Double
    let cols: Int
    let rows: Int
    var stale: Bool
    var retryAfter: TimeInterval? = nil
    var bytes: Int { image.bytesPerRow * image.height }
}
enum DeskImageResponse: Sendable {
    case image(DeskCapturedImage)
    case unchanged(stale: Bool, retryAfter: TimeInterval? = nil)
}

/// One desk owns this cache. It never writes image bytes or terminal text.
@MainActor @Observable
final class DeskImageLoader {
    nonisolated static let maximumBytes = 48 * 1024 * 1024
    private let base: String
    private let client: DeskClient
    private let countLimit: Int
    private let byteLimit: Int
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private var cache: [DeskImageKey: DeskCapturedImage] = [:]
    private var states: [DeskImageSlot: DeskCapturedState] = [:]
    private var nativeOnly: Set<DeskImageKey> = []
    private(set) var unsupported: Set<String> = []
    @ObservationIgnored private var order: [DeskImageKey] = []
    @ObservationIgnored private var bytes = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var nextSerial = 0
    @ObservationIgnored private var queue: [DeskImageKey] = []
    @ObservationIgnored private var active: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeKeys: [UUID: DeskImageKey] = [:]
    @ObservationIgnored private var visibleSlots: Set<DeskImageSlot>?
    @ObservationIgnored private var retryTasks: [DeskImageSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var retryTokens: [DeskImageSlot: UUID] = [:]

    init(base: String, client: DeskClient = DeskClient(), countLimit: Int = 24, byteLimit: Int = maximumBytes,
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.base = base; self.client = client
        self.countLimit = max(1, countLimit); self.byteLimit = max(1, byteLimit)
        self.sleep = sleep
    }

    static func eligible(_ screen: DeskSnapshot?) -> Bool {
        screen?.image == true && screen?.kind == "cells" && screen?.reason == nil
    }
    func usesImage(_ screen: DeskSnapshot?) -> Bool {
        Self.eligible(screen) && !unsupported.contains(screen?.tabId ?? "")
    }
    func frame(tab: String, scale: DeskImageScale) -> DeskCapturedImage? {
        let slot = DeskImageSlot(tabID: tab, scale: scale)
        return states[slot]?.displayed.flatMap { cache[$0] }
    }
    func failed(tab: String, scale: DeskImageScale) -> Bool {
        states[DeskImageSlot(tabID: tab, scale: scale)]?.failed == true
    }
    func zoomScale(tab: String, revision: String? = nil) -> DeskImageScale {
        let revision = revision ?? states[DeskImageSlot(tabID: tab, scale: .two)]?.requested?.revision
        let limited = revision.map { nativeOnly.contains(DeskImageKey(tabID: tab, revision: $0, scale: .two)) } ?? false
        return (frame(tab: tab, scale: .native)?.scale ?? 0) >= 2 || limited ? .native : .two
    }
    var statistics: (count: Int, bytes: Int, active: Int, queued: Int) { (cache.count, bytes, active.count, queue.count) }

    func request(_ screen: DeskSnapshot, scale: DeskImageScale) {
        guard usesImage(screen) else { return }
        var key = DeskImageKey(tabID: screen.tabId, revision: screen.rev, scale: scale)
        if nativeOnly.contains(key) { key.scale = .native }
        request(key)
    }
    private func request(_ key: DeskImageKey) {
        guard states[key.slot]?.requested != key else { return }
        cancelRetry(key.slot)
        var state = states[key.slot] ?? DeskCapturedState()
        nextSerial += 1
        state.requested = key; state.requestSerial = nextSerial; state.retryCount = 0
        if let hit = cache[key] { useCached(hit, key: key, state: &state) }
        states[key.slot] = state
        queue.removeAll { $0.slot == key.slot }
        guard cache[key] == nil || state.failed, !activeKeys.values.contains(key) else { return }
        queue.append(key)
        pump()
    }

    /// A scene pause stops work without changing which frames are on screen.
    func pauseTransfers() {
        cancelTransfers { _ in true }
        for key in queue { states[key.slot]?.requested = nil }
        queue.removeAll()
        for slot in Array(retryTasks.keys) { cancelRetry(slot); states[slot]?.requested = nil }
    }

    /// Zoom protects its native placeholder only until the chosen image exists.
    func setVisibleSlots(_ slots: Set<DeskImageSlot>) {
        let previous = visibleSlots ?? []
        visibleSlots = slots
        for slot in slots.subtracting(previous) where states[slot]?.failed == true
            && !(slot.scale == .native && previous.contains(DeskImageSlot(tabID: slot.tabID, scale: .two))) {
            states[slot]?.requested = nil; states[slot]?.retryCount = 0
            cancelRetry(slot)
        }
        cancelTransfers { !self.allowed($0.slot) }
        for key in queue where !allowed(key.slot) { states[key.slot]?.requested = nil }
        queue.removeAll { !allowed($0.slot) }
        for slot in Array(retryTasks.keys) where !allowed(slot) { cancelRetry(slot); states[slot]?.requested = nil }
        trim()
        pump()
    }
    func retainTabs(_ tabs: Set<String>) {
        cancelTransfers { !tabs.contains($0.tabID) }
        for slot in Array(retryTasks.keys) where !tabs.contains(slot.tabID) { cancelRetry(slot) }
        states = states.filter { tabs.contains($0.key.tabID) }
        unsupported.formIntersection(tabs)
        nativeOnly = Set(nativeOnly.filter { tabs.contains($0.tabID) })
        queue.removeAll { !tabs.contains($0.tabID) }
        for key in order where !tabs.contains(key.tabID) { evict(key) }
        pump()
    }
    func removeAll() {
        generation += 1
        queue.removeAll(); states.removeAll(); cache.removeAll(); order.removeAll(); bytes = 0
        unsupported.removeAll(); nativeOnly.removeAll(); visibleSlots = nil
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll(); retryTokens.removeAll()
        for task in active.values { task.cancel() }
        active.removeAll()
        activeKeys.removeAll()
    }

    private func pump() {
        while active.count < 2, !queue.isEmpty {
            let key = queue.removeFirst()
            guard var state = states[key.slot], state.requested == key, !unsupported.contains(key.tabID) else { continue }
            if let hit = cache[key], !state.failed {
                useCached(hit, key: key, state: &state)
                states[key.slot] = state
                continue
            }
            guard !activeKeys.values.contains(key) else { continue }
            let token = UUID(), epoch = generation
            let serial = state.requestSerial
            let etag = frame(tab: key.tabID, scale: key.scale)?.revision
            activeKeys[token] = key
            active[token] = Task { [weak self, client, base] in
                guard !Task.isCancelled else { return }
                let result: Result<DeskImageResponse, Error>
                do { result = .success(try await client.readImage(base: base, key: key, etag: etag)) }
                catch { result = .failure(error) }
                self?.finish(result, key: key, token: token, epoch: epoch, serial: serial, canceled: Task.isCancelled)
            }
        }
    }
    private func finish(_ result: Result<DeskImageResponse, Error>, key: DeskImageKey,
                        token: UUID, epoch: Int, serial: Int, canceled: Bool) {
        guard activeKeys.removeValue(forKey: token) != nil else { return }
        active[token] = nil
        defer { trim(); pump() }
        guard !canceled, epoch == generation, var state = states[key.slot],
              !unsupported.contains(key.tabID) else { return }
        // A repeated key joins its original transfer at the newest position.
        let serial = state.requested == key ? state.requestSerial : serial
        guard serial >= state.displayedSerial else { return }
        var retryable = false
        var retryAfter: TimeInterval?
        var fallback: DeskImageKey?
        switch result {
        case .success(.image(let frame)):
            let delivered = DeskImageKey(tabID: key.tabID, revision: frame.revision, scale: key.scale)
            store(frame, key: delivered)
            state.displayed = delivered; state.displayedSerial = serial
            // A slow capture may paint while a newer request is pending. Its
            // success cannot clear a failure belonging to a later request.
            if serial >= state.finishedSerial {
                state.failed = frame.stale; state.finishedSerial = serial
                retryable = frame.stale; retryAfter = frame.retryAfter
            }
        case .success(.unchanged(let stale, let delay)):
            if serial >= state.finishedSerial {
                state.failed = state.displayed.flatMap { cache[$0] } == nil || stale
                state.finishedSerial = serial
                if !state.failed { state.displayedSerial = serial }
                if let displayed = state.displayed, var frame = cache[displayed] {
                    frame.stale = stale; cache[displayed] = frame
                }
                retryable = stale; retryAfter = delay
            }
        case .failure(let error):
            guard serial >= state.finishedSerial else { return }
            if (error as? DeskHTTPError)?.status == 409 {
                unsupported.insert(key.tabID)
                queue.removeAll { $0.tabID == key.tabID }
                cancelTransfers { $0.tabID == key.tabID }
                for slot in Array(retryTasks.keys) where slot.tabID == key.tabID { cancelRetry(slot) }
                for old in order where old.tabID == key.tabID { evict(old) }
                states = states.filter { $0.key.tabID != key.tabID }
                return
            }
            if (error as? DeskImageError) == .oversized, key.scale == .two {
                nativeOnly.insert(key)
                state.failed = false
                fallback = DeskImageKey(tabID: key.tabID, revision: key.revision, scale: .native)
            } else {
                state.failed = true
                let status = (error as? DeskHTTPError)?.status
                retryable = status == 404 || status == 503 || (error as? URLError).map { $0.code != .cancelled } == true
                retryAfter = (error as? DeskHTTPError)?.retryAfter
            }
            state.finishedSerial = serial
        }
        if state.requested == key {
            if retryable, state.retryCount < 3, allowed(key.slot) {
                let delay = max(pow(2, Double(state.retryCount)), retryAfter ?? 0)
                state.retryCount += 1
                scheduleRetry(key, delay: delay)
            } else if !state.failed { cancelRetry(key.slot) }
        }
        states[key.slot] = state
        if let fallback { request(fallback) }
    }
    private func useCached(_ frame: DeskCapturedImage, key: DeskImageKey, state: inout DeskCapturedState) {
        state.displayed = key; state.failed = frame.stale
        state.displayedSerial = state.requestSerial; state.finishedSerial = state.requestSerial
    }
    private func store(_ frame: DeskCapturedImage, key: DeskImageKey) {
        if let old = cache[key] { bytes -= old.bytes }
        order.removeAll { $0 == key }
        cache[key] = frame; order.append(key); bytes += frame.bytes
    }
    private func protectedKeys() -> Set<DeskImageKey> {
        Set((visibleSlots ?? []).compactMap { slot in
            let actual = slot.scale == .two && zoomScale(tab: slot.tabID) == .native
                ? DeskImageSlot(tabID: slot.tabID, scale: .native) : slot
            if let key = states[actual]?.displayed, cache[key] != nil { return key }
            return actual.scale == .two ? states[DeskImageSlot(tabID: slot.tabID, scale: .native)]?.displayed : nil
        })
    }
    private func trim() {
        let protected = protectedKeys()
        let displayed = Set(states.values.compactMap(\.displayed))
        while cache.count > countLimit || bytes > byteLimit {
            let candidates = order.filter { !protected.contains($0) }
            // Keep offscreen pane placeholders ahead of unused revision history.
            // Within each group, discard double captures before native captures.
            guard let old = candidates.first(where: { !displayed.contains($0) && $0.scale == .two })
                ?? candidates.first(where: { !displayed.contains($0) })
                ?? candidates.first(where: { $0.scale == .two })
                ?? candidates.first else { break }
            evict(old)
        }
    }
    private func evict(_ key: DeskImageKey) {
        if let old = cache.removeValue(forKey: key) { bytes -= old.bytes }
        order.removeAll { $0 == key }
        for slot in Array(states.keys) {
            if states[slot]?.displayed == key {
                states[slot]?.displayed = nil; states[slot]?.requested = nil
            } else if states[slot]?.requested == key { states[slot]?.requested = nil }
        }
    }
    private func allowed(_ slot: DeskImageSlot) -> Bool {
        guard let visibleSlots else { return true }
        return visibleSlots.contains(slot)
            || (slot.scale == .native && visibleSlots.contains(DeskImageSlot(tabID: slot.tabID, scale: .two)))
    }
    private func cancelTransfers(where shouldCancel: (DeskImageKey) -> Bool) {
        for (token, key) in activeKeys where shouldCancel(key) {
            active.removeValue(forKey: token)?.cancel(); activeKeys[token] = nil
            states[key.slot]?.requested = nil
        }
    }
    private func cancelRetry(_ slot: DeskImageSlot) {
        retryTasks.removeValue(forKey: slot)?.cancel(); retryTokens[slot] = nil
    }
    private func scheduleRetry(_ key: DeskImageKey, delay: TimeInterval) {
        cancelRetry(key.slot)
        let token = UUID(), epoch = generation
        retryTokens[key.slot] = token
        retryTasks[key.slot] = Task { [weak self, sleep] in
            guard !Task.isCancelled else { return }
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self, self.generation == epoch,
                  self.retryTokens[key.slot] == token, self.states[key.slot]?.requested == key else { return }
            self.retryTasks[key.slot] = nil; self.retryTokens[key.slot] = nil
            self.queue.removeAll { $0.slot == key.slot }
            self.queue.append(key)
            self.pump()
        }
    }
}

enum DeskImageLayout {
    static func fit(image: CGSize, in bounds: CGSize) -> CGRect {
        guard image.width.isFinite, image.height.isFinite, bounds.width.isFinite, bounds.height.isFinite,
              image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let ratio = min(bounds.width / image.width, bounds.height / image.height)
        let size = CGSize(width: image.width * ratio, height: image.height * ratio)
        return CGRect(x: (bounds.width - size.width) / 2, y: bounds.height - size.height,
                      width: size.width, height: size.height)
    }
}
