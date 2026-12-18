import Foundation
import ImageIO

struct DeskHTTPError: Error, Sendable {
    var status: Int
    var retryAfter: TimeInterval? = nil
}
enum DeskImageError: Error, Equatable, Sendable { case oversized }
struct DeskResponse: Sendable {
    var payload: DeskPayload?
    var etag: String?
}

/// The desktop reader has no mutation API and no disk or URL cache.
struct DeskClient: Sendable {
    private static let uncachedSession: URLSession = {
        let configuration = TalkSession.shared.configuration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: TalkRedirectGuard(), delegateQueue: nil)
    }()
    var session: URLSession = DeskClient.uncachedSession

    static func haveValue(_ have: [String: String]) -> String {
        have.sorted { $0.key < $1.key }.prefix(40).map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }
    static func scope(workspace: String?, zoom: String?, have: [String: String]) -> String {
        [workspace ?? "", zoom ?? "", haveValue(have)].joined(separator: "|")
    }
    func request(base: String, workspace: String?, zoom: String?, have: [String: String], etag: String?) throws -> URLRequest {
        let root = try APIClient(base: base, session: session).baseURL
        var parts = URLComponents(url: root.appendingPathComponent("api/desk"), resolvingAgainstBaseURL: false)!
        var query: [URLQueryItem] = []
        if let workspace { query.append(URLQueryItem(name: "workspace", value: workspace)) }
        if let zoom { query.append(URLQueryItem(name: "zoom", value: zoom)) }
        if !have.isEmpty { query.append(URLQueryItem(name: "have", value: Self.haveValue(have))) }
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw ClientError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "GET"
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return PocketDevice.request(request)
    }
    func read(base: String, workspace: String?, zoom: String?, have: [String: String], etag: String?) async throws -> DeskResponse {
        let request = try request(base: base, workspace: workspace, zoom: zoom, have: have, etag: etag)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        let tag = http.value(forHTTPHeaderField: "ETag")
        if http.statusCode == 304 {
            guard etag != nil else { throw ClientError.invalidResponse }
            return DeskResponse(payload: nil, etag: tag ?? etag)
        }
        guard http.statusCode == 200 else { throw DeskHTTPError(status: http.statusCode) }
        let payload = try JSONDecoder().decode(DeskPayload.self, from: data)
        return DeskResponse(payload: payload, etag: tag)
    }

    func imageRequest(base: String, key: DeskImageKey, etag: String? = nil) throws -> URLRequest {
        let root = try APIClient(base: base, session: session).baseURL
        var parts = URLComponents(url: root.appendingPathComponent("api/desk/image"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "tab", value: key.tabID),
                            URLQueryItem(name: "scale", value: key.scale.rawValue),
                            URLQueryItem(name: "rev", value: key.revision)]
        guard let url = parts.url else { throw ClientError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "GET"
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let etag { request.setValue("\"\(etag)\"", forHTTPHeaderField: "If-None-Match") }
        return PocketDevice.request(request)
    }

    func readImage(base: String, key: DeskImageKey, etag: String?) async throws -> DeskImageResponse {
        let request = try imageRequest(base: base, key: key, etag: etag)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        let stale = http.value(forHTTPHeaderField: "X-Desk-Stale") == "1"
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if http.statusCode == 304 {
            guard etag != nil else { throw ClientError.invalidResponse }
            return .unchanged(stale: stale, retryAfter: retryAfter)
        }
        guard http.statusCode == 200 else { throw DeskHTTPError(status: http.statusCode, retryAfter: retryAfter) }
        guard http.mimeType == "image/png", data.count <= DeskImageLoader.maximumBytes,
              let rev = http.value(forHTTPHeaderField: "X-Desk-Rev"), !rev.isEmpty,
              let scale = http.value(forHTTPHeaderField: "X-Desk-Scale").flatMap(Double.init), scale.isFinite, scale > 0,
              let cols = http.value(forHTTPHeaderField: "X-Desk-Cols").flatMap(Int.init), cols > 0,
              let rows = http.value(forHTTPHeaderField: "X-Desk-Rows").flatMap(Int.init), rows > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { throw ClientError.invalidResponse }
        // Inspect dimensions before allocating a decoded bitmap. Division also
        // keeps malicious PNG dimensions from overflowing an Int multiplication.
        guard width <= 16_384, height <= 32_768,
              width <= DeskImageLoader.maximumBytes / 4 / height else { throw DeskImageError.oversized }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw ClientError.invalidResponse }
        guard image.bytesPerRow <= DeskImageLoader.maximumBytes / image.height else { throw DeskImageError.oversized }
        return .image(DeskCapturedImage(image: image, revision: rev, scale: scale, cols: cols, rows: rows,
                                        stale: stale, retryAfter: retryAfter))
    }
}
