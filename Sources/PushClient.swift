import Foundation

enum PushEnvironment: String, Codable, Sendable {
    case development, production

    /// A provisioning profile is a CMS envelope containing an XML property list.
    /// Missing and unreadable profiles use the distribution environment.
    static func resolve(isSimulator: Bool, profile: Data?) -> Self {
        if isSimulator { return .development }
        guard let profile,
              let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil),
              let dictionary = plist as? [String: Any],
              let entitlements = dictionary["Entitlements"] as? [String: Any],
              let raw = entitlements["aps-environment"] as? String,
              let environment = Self(rawValue: raw) else { return .production }
        return environment
    }

    static var current: Self {
        #if targetEnvironment(simulator)
        return resolve(isSimulator: true, profile: nil)
        #else
        let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
        return resolve(isSimulator: false, profile: profile)
        #endif
    }
}

struct PushDeviceRequest: Codable, Equatable, Sendable {
    var token: String
    var environment: PushEnvironment
    var bundleId: String
    var build: String
    var enabled: Bool
    var detail: String = "none"

    static func sanitizedBuild(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._-")
        return String(String.UnicodeScalarView(value.unicodeScalars.filter { allowed.contains($0) }.prefix(32)))
    }
    static func token(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static func validToken(_ token: String) -> Bool {
        token.range(of: "^[0-9a-f]{64,200}$", options: .regularExpression) != nil
    }
}

struct PushDeviceResult: Decodable, Sendable {
    var ok: Bool
    var registered: Bool
    var configured: Bool
}

struct PushStatus: Decodable, Sendable {
    var configured: Bool
    var enabled: Bool
    var devices: Int
    var lastSentAt: Double?
    var lastError: String?
}

enum PushError: Error, Equatable {
    case code(String)
    case http(Int, String)

    static func code(_ error: Error) -> String {
        if let push = error as? PushError {
            switch push {
            case .code(let code), .http(_, let code): return code
            }
        }
        if error is DecodingError { return "invalidResponse" }
        return "unreachable"
    }
}

/// Shares the native talk transport's device headers, Origin, CSRF cache and redirect guard.
/// Only csrfDenied is safe to retry; an ambiguous test send is never repeated.
struct PushClient: Sendable {
    let base: String
    let session: URLSession
    let dryRun: Bool

    init(base: String, session: URLSession? = nil, arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.base = base
        dryRun = TalkLaunch.isDryRun(arguments: arguments) && !PocketStub.active
        self.session = session ?? (dryRun ? TalkSession.dry : TalkSession.shared)
    }

    func status() async throws -> PushStatus {
        try await TalkReadClient(base: base, session: session).get("push/status")
    }

    func device(_ device: PushDeviceRequest) async throws -> PushDeviceResult {
        let result: PushDeviceResult = try await post("push/device", body: JSONEncoder().encode(device))
        guard result.ok, result.registered == device.enabled else { throw PushError.code("invalidResponse") }
        return result
    }

    func test(token: String) async throws {
        struct Body: Encodable { var token: String }
        struct Result: Decodable, Sendable { var ok: Bool; var status: Int }
        let result: Result = try await post("push/test", body: JSONEncoder().encode(Body(token: token)))
        guard result.ok, result.status == 200 else { throw PushError.code("invalidResponse") }
    }

    private func post<T: Decodable & Sendable>(_ endpoint: String, body: Data) async throws -> T {
        var request = try TalkReadClient(base: base).request(endpoint)
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(try PocketCSRF.origin(base), forHTTPHeaderField: "Origin")
        if dryRun {
            request.setValue("YES", forHTTPHeaderField: "X-Pocket-Native-Dry")
            request.setValue("native-dry-only", forHTTPHeaderField: "X-Pocket-CSRF")
        } else {
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
        }
        var (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared)
        if !dryRun, (response as? HTTPURLResponse)?.statusCode == 403,
           (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "csrfDenied" {
            await PocketCSRF.shared.forget(base: base)
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
            (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared)
        }
        guard let response = response as? HTTPURLResponse else { throw PushError.code("invalidResponse") }
        guard (200..<300).contains(response.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw PushError.http(response.statusCode, object?["error"] as? String ?? "http\(response.statusCode)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
