import Foundation
import Observation

/// A picture already on the PC, waiting to go with the question.
struct SeatResearchImage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let path: String
    let thumbnail: Data?
}

/// Persist per PC. Before the response, an attempt has no job ID and must
/// only be looked up, never replayed automatically.
@MainActor final class SeatResearchPendingJobs {
    struct Attempt: Codable, Sendable {
        var token = UUID()
        let query: String
        var jobID: String?
        var uncertainSince: Date?
    }

    static let live = SeatResearchPendingJobs(defaults: .standard)
    static let fixture = SeatResearchPendingJobs(defaults: nil)
    static var current: SeatResearchPendingJobs {
        TalkLaunch.dryRun || PocketStub.active || PocketStore.isTesting ? fixture : live
    }

    private let defaults: UserDefaults?
    private var memory: [String: Attempt] = [:]
    private var starting: [String: (token: UUID, task: Task<SeatResearchJob, Error>)] = [:]

    init(defaults: UserDefaults?) { self.defaults = defaults }

    private func key(_ base: String) -> String { "research.pending:\(base)" }

    func load(base: String) -> Attempt? {
        guard let defaults else { return memory[base] }
        guard let bytes = defaults.data(forKey: key(base)),
              let attempt = try? JSONDecoder().decode(Attempt.self, from: bytes),
              attempt.jobID.map(Destination.validID) != false else { return nil }
        return attempt
    }

    private func write(_ attempt: Attempt, base: String) {
        if let defaults { defaults.set(try? JSONEncoder().encode(attempt), forKey: key(base)) }
        else { memory[base] = attempt }
    }

    func forget(_ attempt: Attempt, base: String) {
        guard load(base: base)?.token == attempt.token else { return }
        if let defaults { defaults.removeObject(forKey: key(base)) }
        else { memory[base] = nil }
    }

    func recognize(_ job: SeatResearchJob, for attempt: Attempt, base: String) {
        guard load(base: base)?.token == attempt.token else { return }
        if job.endsWithoutTalk { forget(attempt, base: base) }
        else {
            var accepted = attempt
            accepted.jobID = job.id
            write(accepted, base: base)
        }
    }

    func start(_ request: SeatResearchRequest, client: SeatResearchClient) -> Attempt {
        let base = client.launch.base
        if let existing = load(base: base) { return existing }
        // Save a fallback before the POST in case the app exits before the
        // transport reports whether the request was accepted.
        let attempt = Attempt(query: request.query, uncertainSince: .now)
        write(attempt, base: base)
        // Closing the sheet cancels its reads, not the POST that may already
        // have reached the PC. A reopened screen joins the same task.
        let task = Task { () throws -> SeatResearchJob in
            defer { if starting[base]?.token == attempt.token { starting[base] = nil } }
            do {
                let job = try await client.start(request)
                recognize(job, for: attempt, base: base)
                return job
            } catch {
                if (error as? SeatResearchError) == .startUnconfirmed {
                    if var saved = load(base: base), saved.token == attempt.token {
                        saved.uncertainSince = .now
                        write(saved, base: base)
                    }
                } else {
                    forget(attempt, base: base)
                }
                throw error
            }
        }
        starting[base] = (attempt.token, task)
        return attempt
    }

    func post(for attempt: Attempt, base: String) -> Task<SeatResearchJob, Error>? {
        guard let active = starting[base], active.token == attempt.token else { return nil }
        return active.task
    }
}

@MainActor @Observable final class SeatResearchStore {
    private let client: SeatResearchClient
    private let pendingJobs: SeatResearchPendingJobs
    private var pending: SeatResearchPendingJobs.Attempt?
    private(set) var loading = true
    private(set) var agent: LaunchAgent?
    private(set) var waiting = false
    private(set) var error: String?
    var query = ""
    var depth: SeatResearchDepth = .quick
    var spec = SeatSpecSelection()
    /// Pictures pasted or picked for this question, in the order they came.
    private(set) var images: [SeatResearchImage] = []
    private(set) var uploading = 0
    static let imageLimit = 4

    init(client: SeatResearchClient, pendingJobs: SeatResearchPendingJobs? = nil) {
        self.client = client
        let jobs = pendingJobs ?? .current
        self.pendingJobs = jobs
        pending = jobs.load(base: client.launch.base)
        if let pending { query = pending.query }
    }

    private var base: String { client.launch.base }
    var hasPendingJob: Bool { pending != nil }
    var editingDisabled: Bool { waiting || hasPendingJob }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var queryTooLong: Bool { trimmedQuery.unicodeScalars.count > 1_000 }
    var canSubmit: Bool {
        !editingDisabled && agent != nil && !trimmedQuery.isEmpty && !queryTooLong && uploading == 0
    }
    /// Room for one more, counting the ones still on their way.
    var canAttach: Bool { !editingDisabled && images.count + uploading < Self.imageLimit }

    /// A reduced JPEG (`TalkAttachment.jpeg`) to the PC; it joins the
    /// question once the PC has it. Nil data means the reduction failed.
    func attach(_ jpeg: Data?) async {
        guard canAttach else { return }
        guard let jpeg else { error = Copy.researchAttachTooLarge; return }
        uploading += 1
        defer { uploading -= 1 }
        do {
            let path = try await client.upload(jpeg)
            // The form may have been sent or reset while the picture travelled.
            guard !editingDisabled, images.count < Self.imageLimit else { return }
            images.append(SeatResearchImage(path: path, thumbnail: TalkAttachment.thumbnail(jpeg)))
            error = nil
        } catch {
            self.error = (error as? SeatResearchError ?? .imageUpload).errorDescription
        }
    }

    /// The photo library could not hand the picture over (e.g. not downloaded).
    func attachmentUnreadable() { error = Copy.researchAttachFailed }

    func removeImage(_ id: UUID) {
        guard !editingDisabled else { return }
        images.removeAll { $0.id == id }
    }

    func loadMenu() async {
        do {
            agent = try await client.launch.menu().agents.first { $0.target == "claude" && $0.acceptsSpec }
        } catch {
            agent = nil
        }
        loading = false
    }

    private func restorePending() {
        if pending == nil, let saved = pendingJobs.load(base: base) {
            pending = saved
            query = saved.query
        }
    }

    func startNew() {
        guard !waiting, let pending else { return }
        pendingJobs.forget(pending, base: base)
        resetForm()
    }

    private func resetForm() {
        pending = nil
        query = ""
        depth = .quick
        spec = SeatSpecSelection()
        images = []
        error = nil
    }

    func resume(openTalk: @MainActor (Destination) -> Bool) async -> Destination? {
        guard !waiting, !Task.isCancelled else { return nil }
        restorePending()
        guard let attempt = pending else { return nil }
        guard pendingJobs.load(base: base)?.token == attempt.token else {
            // This form can outlive the saved attempt. Do not resume a stale
            // ID or discard a different attempt that has since been saved.
            resetForm()
            return nil
        }
        return await wait(for: attempt, openTalk: openTalk)
    }

    func submit(openTalk: @MainActor (Destination) -> Bool) async -> Destination? {
        guard canSubmit, let agent, !Task.isCancelled else { return nil }
        guard pendingJobs.load(base: base) == nil else {
            // Another form saved an attempt after this one opened. It is not
            // this form's to replace, and adopting it would overwrite the draft.
            error = Copy.researchAnotherAttempt
            return nil
        }
        let attempt = pendingJobs.start(.init(query: trimmedQuery, depth: depth,
                                              model: spec.resolvedModel(agent),
                                              effort: spec.resolvedEffort(agent),
                                              images: images.isEmpty ? nil : images.map(\.path)), client: client)
        pending = attempt
        query = attempt.query
        return await wait(for: attempt, openTalk: openTalk)
    }

    private func jobID(for attempt: SeatResearchPendingJobs.Attempt) async throws -> String? {
        if let id = attempt.jobID { return id }
        if let post = pendingJobs.post(for: attempt, base: base) {
            do {
                let job = try await post.value
                try Task.checkCancellation()
                _ = try job.launchedSeat()
                return job.id
            } catch SeatResearchError.startUnconfirmed {
                try Task.checkCancellation()
            }
        }
        guard let saved = pendingJobs.load(base: base), saved.token == attempt.token else { return nil }
        if let id = saved.jobID { return id }
        // Older saved attempts without an accepted ID or a timestamp do not
        // have a safe lookup window. Keep them for review or explicit discard.
        guard let uncertainSince = saved.uncertainSince else { throw SeatResearchError.startNotFound }

        let found: SeatResearchJob?
        do { found = try await client.findRecentJob(query: saved.query, uncertainSince: uncertainSince) }
        catch { throw SeatResearchError.startUnconfirmed }
        try Task.checkCancellation()
        guard pendingJobs.load(base: base)?.token == attempt.token else { return nil }
        guard let found else { throw SeatResearchError.startNotFound }
        pendingJobs.recognize(found, for: attempt, base: base)
        _ = try found.launchedSeat()
        return found.id
    }

    private func wait(for attempt: SeatResearchPendingJobs.Attempt,
                      openTalk: @MainActor (Destination) -> Bool) async -> Destination? {
        guard !waiting else { return nil }
        waiting = true; error = nil
        defer { waiting = false }
        do {
            let acceptedID = try await jobID(for: attempt)
            try Task.checkCancellation()
            guard let acceptedID else {
                if pendingJobs.load(base: base) != nil {
                    // Another form's attempt replaced the save while this
                    // request was unconfirmed. Keep what was typed and say so.
                    pending = nil
                    error = Copy.researchAnotherAttempt
                } else {
                    resetForm()
                }
                return nil
            }
            pending?.jobID = acceptedID
            let id = try await client.talkID(for: acceptedID) { [pendingJobs, base] in
                pendingJobs.forget(attempt, base: base)
            }
            try Task.checkCancellation()
            let destination = Destination.talk(id)
            guard openTalk(destination) else { return nil }
            pendingJobs.forget(attempt, base: base)
            pending = nil
            return destination
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return nil }
            let problem = error as? SeatResearchError ?? .communication
            if problem.jobEnded {
                pendingJobs.forget(attempt, base: base)
                pending = nil
            } else if pending?.jobID == nil, pendingJobs.load(base: base)?.token != attempt.token {
                // The POST explicitly refused the attempt; persistence has
                // already been cleared by its owner.
                pending = nil
            }
            self.error = problem.errorDescription
            return nil
        }
    }
}
