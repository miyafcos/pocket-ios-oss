import Foundation
import Observation

enum SeatResearchDepth: String, CaseIterable, Encodable, Sendable {
    case quick, deep, insight

    var title: String {
        switch self {
        case .quick: Copy.researchQuick
        case .deep: Copy.researchDeep
        case .insight: Copy.researchInsight
        }
    }

    var detail: String {
        switch self {
        case .quick: Copy.researchQuickDetail
        case .deep: Copy.researchDeepDetail
        case .insight: Copy.researchInsightDetail
        }
    }
}

struct SeatResearchRequest: Encodable, Sendable {
    let via = "seat"
    var query: String
    var depth: SeatResearchDepth
    var model: String?
    var effort: String?
    /// Server paths from /upload. Left out of the body when there are none.
    var images: [String]?
}

struct SeatResearchJob: Decodable, Sendable {
    struct Seat: Decodable, Sendable {
        let workspaceId: String?
        let tabId: String?
        let sessionId: String?
    }
    struct Address: Sendable {
        let workspaceID: String
        let tabID: String
        let terminalID: String?
    }

    let id: String
    let via: String?
    let status: String
    let error: String?
    let seat: Seat?
    let query: String?
    let createdAt: String?

    struct Envelope: Decodable, Sendable { let job: SeatResearchJob }
    struct List: Decodable, Sendable { let jobs: [SeatResearchJob] }

    var ended: Bool { ["done", "failed", "canceled"].contains(status) }

    // A completed job with a seat can still be opened after a status timeout.
    var endsWithoutTalk: Bool { ended && (try? launchedSeat()) == nil }

    func launchedSeat() throws -> Address? {
        if status == "failed" { throw SeatResearchError.jobFailed(error) }
        if status == "canceled" { throw SeatResearchError.canceled }
        guard let workspace = seat?.workspaceId, !workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let tab = seat?.tabId, !tab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if status == "done" { throw SeatResearchError.finishedWithoutSeat }
            return nil
        }
        return Address(workspaceID: workspace, tabID: tab, terminalID: seat?.sessionId)
    }
}

enum SeatResearchError: LocalizedError, Equatable {
    case rejected(String), jobFailed(String?), timedOut, canceled, finishedWithoutSeat
    case jobNotFound, communication, startUnconfirmed, startNotFound, dryRun, imageUpload

    var jobEnded: Bool {
        switch self {
        case .jobFailed, .canceled, .finishedWithoutSeat, .jobNotFound: true
        default: false
        }
    }

    private static func serverMessage(_ reason: String?) -> String {
        switch reason?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "", "seatLaunchFailed", "launchFailed": Copy.researchLaunchFailed
        case "tooManyActive": Copy.researchTooManyActive
        case "invalidQuery": Copy.researchInvalidQuery
        case "launchModelInvalid", "launchEffortInvalid": Copy.researchSpecRejected
        case "jobNotFound": Copy.researchNotFound
        case "interrupted": Copy.researchInterrupted
        case "researchFailed": Copy.researchFailed
        case "timedOut": Copy.researchJobTimedOut
        case "seatExited": Copy.researchSeatExited
        case "invalidImages", "imagesMissing": Copy.researchInvalidImages
        case let message?:
            message.range(of: #"\p{Han}|\p{Hiragana}|\p{Katakana}"#, options: .regularExpression) != nil
                ? message : Copy.researchStopped(message)
        }
    }

    var errorDescription: String? {
        switch self {
        case .rejected(let code): Self.serverMessage(code)
        case .jobFailed(let reason): Self.serverMessage(reason)
        case .timedOut: Copy.researchTimedOut
        case .canceled: Copy.researchCanceled
        case .finishedWithoutSeat: Copy.researchFinished
        case .jobNotFound: Copy.researchNotFound
        case .communication: Copy.researchConnectionFailed
        case .startUnconfirmed: Copy.researchStartUnconfirmed
        case .startNotFound: Copy.researchStartNotFound
        case .dryRun: Copy.seatEntryDryRun
        case .imageUpload: Copy.researchAttachFailed
        }
    }
}

struct SeatResearchClient: Sendable {
    let launch: LaunchClient
    var waitLimit: Duration = .seconds(LaunchStore.waitLimit)

    private var reader: TalkReadClient { TalkReadClient(base: launch.base, session: launch.session) }

    /// One reduced picture to the PC's upload folder, the same endpoint the
    /// talk composer uses. Returns the path the seat will be told to open.
    func upload(_ jpeg: Data) async throws -> String {
        guard !launch.dryRun else { throw SeatResearchError.dryRun }
        let body = try JSONSerialization.data(withJSONObject: [
            "dataBase64": jpeg.base64EncodedString(), "mime": "image/jpeg", "seatKind": "launch",
        ])
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await launch.postJSON("upload", body: body) }
        catch { throw SeatResearchError.imageUpload }
        guard response.statusCode == 200,
              let path = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["path"] as? String,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SeatResearchError.imageUpload
        }
        return path
    }

    func start(_ request: SeatResearchRequest) async throws -> SeatResearchJob {
        guard !launch.dryRun else { throw SeatResearchError.dryRun }
        let body = try JSONEncoder().encode(request)
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await launch.postJSON("research", body: body, sendFailure: SeatResearchError.startUnconfirmed)
        } catch SeatResearchError.startUnconfirmed { throw SeatResearchError.startUnconfirmed }
        catch { throw SeatResearchError.communication }

        guard response.statusCode == 202 || response.statusCode == 200 else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            if let code, !code.isEmpty { throw SeatResearchError.rejected(code) }
            if (400..<500).contains(response.statusCode) { throw SeatResearchError.communication }
            throw SeatResearchError.startUnconfirmed
        }
        guard let job = (try? JSONDecoder().decode(SeatResearchJob.Envelope.self, from: data))?.job,
              job.via == "seat", Destination.validID(job.id) else { throw SeatResearchError.startUnconfirmed }
        return job
    }

    /// /research also lists legacy jobs, whose public rows do not contain via.
    /// The server removes control characters from query before storing it.
    func findRecentJob(query: String, uncertainSince: Date, now: Date? = nil) async throws -> SeatResearchJob? {
        let list: SeatResearchJob.List = try await reader.get("research")
        let clockSkew: TimeInterval = 120
        let earliest = uncertainSince.addingTimeInterval(-120 - clockSkew)
        let latest = (now ?? Date()).addingTimeInterval(clockSkew)
        let expected = Self.serverQuery(query)
        let formatter = ISO8601DateFormatter()
        var best: (job: SeatResearchJob, date: Date)?
        for job in list.jobs where job.via == "seat" && Destination.validID(job.id) {
            guard let query = job.query, Self.serverQuery(query) == expected,
                  let createdAt = job.createdAt, let date = formatter.date(from: createdAt),
                  date >= earliest, date <= latest else { continue }
            if let best, best.date >= date { continue }
            best = (job, date)
        }
        return best?.job
    }

    private static func serverQuery(_ query: String) -> String {
        String(String.UnicodeScalarView(query.unicodeScalars.filter {
            $0.value >= 32 && !(127...159).contains($0.value)
        }))
    }

    private func readJob(_ id: String, timeout: TimeInterval) async throws -> SeatResearchJob {
        let envelope: SeatResearchJob.Envelope
        do { envelope = try await reader.get("research/\(id)", timeout: timeout) }
        catch ClientError.http(404) { throw SeatResearchError.jobNotFound }
        guard envelope.job.id == id, envelope.job.via == "seat" else { throw SeatResearchError.communication }
        return envelope.job
    }

    func talkID(for jobID: String, onEnded: @escaping @MainActor @Sendable () -> Void) async throws -> String {
        // One polling loop and deadline cover both discovery of the seat and
        // its Claude ID. A failed row may still carry a usable-looking seat.
        try await poll { timeout in
            let job = try await readJob(jobID, timeout: timeout)
            if job.endsWithoutTalk { await onEnded() }
            guard let seat = try job.launchedSeat() else { return nil }
            let status = try await launch.status(workspaceID: seat.workspaceID, tabID: seat.tabID, timeout: timeout)
            if status.exists == false {
                // A running job may still be creating its tab. A completed one cannot.
                guard job.status == "done" else { return nil }
                await onEnded()
                throw SeatResearchError.finishedWithoutSeat
            }
            guard let id = status.claudeSessionId, id != seat.terminalID, Destination.validID(id) else { return nil }
            let latest = try await readJob(jobID, timeout: timeout)
            if latest.endsWithoutTalk { await onEnded() }
            guard let confirmed = try latest.launchedSeat(),
                  confirmed.workspaceID == seat.workspaceID, confirmed.tabID == seat.tabID,
                  id != confirmed.terminalID else { return nil }
            return id
        }
    }

    /// Same cadence as the launcher. A failed read is not evidence of a failed
    /// job. A confirmed final state or a 404 on the job itself is.
    private func poll<Value: Sendable>(_ read: @escaping @Sendable (TimeInterval) async throws -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now + waitLimit
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                func remaining() -> TimeInterval {
                    let parts = ContinuousClock.now.duration(to: deadline).components
                    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                }
                var attempt = 0
                while remaining() > 0 {
                    try await Task.sleep(for: .seconds(max(0, min(LaunchStore.pollWait(attempt: attempt), remaining()))))
                    try Task.checkCancellation()
                    let budget = remaining()
                    guard budget > 0 else { break }
                    do {
                        if let value = try await read(budget), remaining() > 0 { return value }
                    } catch let error as SeatResearchError where error.jobEnded {
                        throw error
                    } catch {
                        try Task.checkCancellation()
                    }
                    attempt += 1
                }
                throw SeatResearchError.timedOut
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw SeatResearchError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw SeatResearchError.timedOut }
            return result
        }
    }
}
