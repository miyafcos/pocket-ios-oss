import Foundation

struct SeatCloseClient: Sendable {
    let base: String
    let session: URLSession
    let dryRun: Bool

    init(base: String, session: URLSession? = nil, arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.base = base
        dryRun = TalkLaunch.isDryRun(arguments: arguments)
        self.session = session ?? (dryRun ? TalkSession.dry : TalkSession.shared)
    }

    func close(_ target: SeatCloseTarget, confirmBusy: Bool) async throws -> SeatCloseResult {
        var request = try TalkReadClient(base: base, session: session).request("tab/close")
        request.httpMethod = "POST"
        request.httpBody = try target.body(confirmBusy: confirmBusy)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(try PocketCSRF.origin(base), forHTTPHeaderField: "Origin")
        if dryRun {
            request.setValue("YES", forHTTPHeaderField: "X-Pocket-Native-Dry")
            request.setValue("native-dry-only", forHTTPHeaderField: "X-Pocket-CSRF")
        } else {
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
        }
        var (data, response) = try await session.data(for: PocketDevice.request(request), delegate: PocketHTTPMetrics.shared)
        if !dryRun, (response as? HTTPURLResponse)?.statusCode == 403 {
            await PocketCSRF.shared.forget(base: base)
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
            (data, response) = try await session.data(for: PocketDevice.request(request), delegate: PocketHTTPMetrics.shared)
        }
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        let result = SeatCloseResult.classify(status: http.statusCode, data: data)
        if result == .closed {
            let body = try JSONDecoder().decode(SeatCloseResponse.self, from: data)
            guard body.tabId == target.tabID, body.terminalSessionId == target.terminalSessionID else { return .unverified }
        }
        return result
    }
}
