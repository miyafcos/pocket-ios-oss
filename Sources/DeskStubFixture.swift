import Foundation
import CryptoKit
import os
import CoreGraphics
import ImageIO

/// Contract-shaped, fictional data. Enabled only inside PocketStub.
enum DeskStubFixture {
    static var active: Bool { PocketStub.active && TalkLaunch.argument("-PocketStubDesk") != nil }
    private struct State: Sendable {
        var requests = 0
        var zoomRequests = 0
        var startedAt = Date().timeIntervalSince1970 * 1000
        var backgroundCount: Int?
        var resumedWithoutRequests = false
        var imageRequests = 0
        var nativeRequests = 0
        var doubleRequests = 0
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static func prepare() { state.withLock { $0 = State() } }
    static func sceneChanged(active: Bool) {
        guard Self.active else { return }
        state.withLock {
            if active, let count = $0.backgroundCount {
                $0.resumedWithoutRequests = count == $0.requests + $0.imageRequests
                $0.backgroundCount = nil
            } else if !active, $0.backgroundCount == nil { $0.backgroundCount = $0.requests + $0.imageRequests }
        }
    }
    static var probe: String {
        state.withLock { "requests=\($0.requests) paused=\($0.resumedWithoutRequests) images=\($0.imageRequests) native=\($0.nativeRequests) double=\($0.doubleRequests)" }
    }

    static func answer(_ request: URLRequest) -> (Int, String, Double)? {
        guard active, request.url?.path.hasSuffix("/api/desk") == true else { return nil }
        guard (request.httpMethod ?? "GET") == "GET" else { return (405, "{}", 0) }
        let scene = TalkLaunch.argument("-PocketStubDesk") ?? "cells"
        let capture = state.withLock { value -> (Int, Double) in
            value.requests += 1
            return (value.requests, value.startedAt)
        }
        if scene == "missing" { return (404, #"{"error":"notFound"}"#, 0) }
        if scene == "disconnect", capture.0 > 2 { return (503, "{}", 0) }
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        var have: [String: String] = [:]
        for pair in (value("have") ?? "").split(separator: ",").prefix(40) {
            let parts = pair.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 { have[parts[0]] = parts[1] }
        }
        let pc = scene == "follow" && capture.0 >= 3 ? "ws1" : "ws0"
        var object = sample(now: Date().timeIntervalSince1970 * 1000, outputAt: capture.1,
                            workspace: value("workspace") ?? pc, pc: pc, simple: scene == "lines",
                            feed: scene != "unknown", zoom: value("zoom"), have: have,
                            pcZoom: scene == "pcZoom", approximate: scene == "approximate",
                            images: scene.hasPrefix("image"), antigravity: scene == "agy")
        if scene == "zoomStale", value("zoom") != nil {
            let failed = state.withLock { state in
                state.zoomRequests += 1
                return state.zoomRequests > 1
            }
            if failed, var snapshot = object["zoom"] as? [String: Any] {
                snapshot["stale"] = true; snapshot["reason"] = "readFailed"
                object["zoom"] = snapshot
            }
        }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let tag = etag(data)
        if request.value(forHTTPHeaderField: "If-None-Match") == tag { return (304, "", 0) }
        return (200, String(decoding: data, as: UTF8.self), 0.03)
    }
    static func etag(_ data: Data) -> String? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        object["generatedAt"] = nil
        guard let stable = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return "\"" + SHA256.hash(data: stable).prefix(8).map { String(format: "%02x", $0) }.joined() + "\""
    }
    static func headers(_ request: URLRequest, body: Data) -> [String: String] {
        guard active, request.url?.path.hasSuffix("/api/desk") == true else { return [:] }
        return ["ETag": etag(body) ?? request.value(forHTTPHeaderField: "If-None-Match") ?? "\"desk\""]
    }

    /// Bundled fictional PC captures are the only disk-backed image fixture.
    /// Production captures go directly from URLSession to the bounded memory cache.
    static func image(_ request: URLRequest) -> (status: Int, body: Data, headers: [String: String], delay: Double)? {
        guard active, request.url?.path.hasSuffix("/api/desk/image") == true else { return nil }
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let scale = value("scale") ?? "native"
        let count = state.withLock { state -> Int in
            state.imageRequests += 1
            if scale == "native" { state.nativeRequests += 1 } else { state.doubleRequests += 1 }
            return state.imageRequests
        }
        let scene = TalkLaunch.argument("-PocketStubDesk") ?? ""
        let headers = ["Content-Type": "image/png", "Cache-Control": "no-store", "X-Desk-Rev": value("rev") ?? "capture",
                       "X-Desk-Scale": scale == "2" ? "2" : "1", "X-Desk-Cols": "120", "X-Desk-Rows": "40"]
        if scene == "imageUnsupported" { return (409, Data(), headers, 0.03) }
        if scene == "imageNoFrame" { return (503, Data(), headers, 0.03) }
        if scene == "imageFailure", count > 3 { return (503, Data(), headers, 0.03) }
        if scene == "imageMarkers", let data = markedImage(scale: scale == "2" ? 2 : 1) {
            return (200, data, headers, 0.15)
        }
        let name = scale == "2" ? "DeskCaptureDouble" : "DeskCaptureNative"
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"), let data = try? Data(contentsOf: url) else {
            return (503, Data(), headers, 0)
        }
        return (200, data, headers, 0.15)
    }

    /// Fictional solid landmarks make image bounds and pan distance measurable.
    /// Like the supplied samples, native and double may have different aspects.
    private static func markedImage(scale: Int) -> Data? {
        let width = 480, height = scale == 2 ? 960 : 384
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width * scale, height: height * scale,
                                      bitsPerComponent: 8, bytesPerRow: width * scale * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        func fill(_ rect: CGRect, _ color: [CGFloat]) {
            context.setFillColor(CGColor(colorSpace: space, components: color)!)
            context.fill(CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
        }
        fill(CGRect(x: 0, y: 0, width: width, height: height), [CGFloat(166) / 255, CGFloat(30) / 255, CGFloat(110) / 255, 1])
        fill(CGRect(x: 0, y: 0, width: width, height: 16), [1, CGFloat(60) / 255, CGFloat(60) / 255, 1])
        fill(CGRect(x: 0, y: height - 160, width: width, height: 24), [1, CGFloat(210) / 255, 0, 1])
        fill(CGRect(x: 0, y: height - 16, width: width, height: 16), [0, CGFloat(220) / 255, CGFloat(160) / 255, 1])
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func sample(now: Double = 1_790_000_000_000, outputAt: Double? = nil, workspace: String = "ws0",
                       pc: String = "ws0", simple: Bool = false, feed: Bool = true, zoom: String? = nil,
                       have: [String: String] = [:], pcZoom: Bool = false, approximate: Bool = false,
                       images: Bool = false, antigravity: Bool = false) -> [String: Any] {
        let output = outputAt ?? now
        let names = ["サンプル学院", "サンプル企画", "検証室"]
        let summaries: [[String: Any]] = names.enumerated().map { index, name in
            ["id": "ws\(index)", "name": name, "windowLabel": index == 2 ? "別の窓" : NSNull(),
             "pcActive": pc == "ws\(index)", "working": 2, "waiting": 1, "done": 1, "tabs": 8]
        }
        let theme: [String: Any] = ["foreground": "#d4d4d4", "background": "#1e1e1e", "cursor": "#ffffff",
                                    "palette": DeskTerminalColors.ansi]
        func screen(_ id: String, index: Int, isZoom: Bool) -> [String: Any] {
            let reason: String? = index == 4 ? "notStarted" : index == 5 ? "noProcess" : nil
            let rev = String(format: "%016x", (isZoom ? 100 : 1) + index)
            let kind = reason == nil ? (simple ? "lines" : "cells") : "none"
            var result: [String: Any] = ["tabId": id, "rev": rev, "changed": have[id] != rev,
                                        "stale": false, "kind": kind, "reason": reason as Any? ?? NSNull()]
            let captured = images && kind == "cells" && [0, 1, 6].contains(index)
            result["image"] = captured
            if have[id] == rev { return result }
            let extra = isZoom ? 96 : 0
            result["cols"] = 40; result["rows"] = 50
            result["cursor"] = ["col": 4, "row": 49, "visible": true]
            result["atBottom"] = true; result["alternateScreen"] = index == 1
            result["scrollbackLines"] = extra; result["theme"] = theme
            if captured {
                result["cols"] = 120; result["rows"] = 40; result["scrollbackLines"] = 0
                var captureTheme = theme; captureTheme["background"] = "#2e3440"
                result["theme"] = captureTheme
            }
            if reason == nil {
                if simple {
                    result["lines"] = (0..<(50 + extra)).map { "\($0): サンプルの出力 — 端末の折り返しを確認しています" }
                } else {
                    result["lines"] = (0..<(50 + extra)).map { row -> [[Any]] in
                        if row % 7 == 6 { return [] }
                        return [[0, 1, String(format: "%02d ", row), 8, NSNull(), 0],
                                [3, 2, "画面確認", NSNull(), NSNull(), row % 3 == 0 ? 1 : 0],
                                [12, 1, " read-only sample output", "#88c0d0", NSNull(), row % 5 == 0 ? 4 : 0]]
                    }
                }
            }
            return result
        }
        let states = ["working", "waiting", "done", "idle", "idle", "idle", "working"]
        var panes: [[String: Any]] = []
        for index in 0..<7 {
            let id = "desk-\(workspace)-tab\(index)"
            var tab: [String: Any] = ["tabId": id, "paneId": "p\(index)", "title": "\(workspace == "ws0" ? "学院" : "企画")の席 \(index + 1)",
                                      "agent": "claude", "kind": "terminal", "status": states[index],
                                      "uiState": feed ? states[index] : NSNull(), "agentStatusStale": !feed,
                                      "lifecycle": index == 4 ? "declared" : index == 5 ? "closed" : "running",
                                      "lastOutputAt": (index == 0 && outputAt != nil ? now : output) - (index == 6 ? 140_000 : 3_000),
                                      "claudeSessionId": index == 0 ? PocketStub.room : "deskroom\(index)", "linkable": true,
                                      "activity": "output", "attention": NSNull(), "health": "ok"]
            if index == 5 { tab["processStatusReason"] = "no_live_pty_session" }
            if antigravity && index == 0 {
                tab["agent"] = "agy"
                tab["appKind"] = "antigravity"
                tab["claudeSessionId"] = nil
                tab["terminalSessionId"] = AntigravityStubFixture.terminalID
                tab["sessionStatus"] = ["model": AntigravityStubFixture.model, "effort": "low"]
            }
            var tabs = [tab]
            if index == 0 {
                tabs.append(["tabId": "desk-hidden", "title": "裏の資料", "kind": "web", "lifecycle": "running", "uiState": "idle",
                             "status": "idle", "linkable": false, "lastOutputAt": output - 60_000])
            }
            panes.append(["id": "p\(index)", "activeTabId": id, "pcFocused": index == 0, "tabs": tabs, "screen": screen(id, index: index, isZoom: false)])
        }
        let columns: [[String: Any]] = (0..<5).map { index in
            let rows: [[String: Any]] = index == 1 || index == 2
                ? [["paneId": "p\(index)", "height": 0.55], ["paneId": "p\(index + 4)", "height": 0.45]]
                : [["paneId": "p\(index)", "height": 1.0]]
            return ["width": index == 0 ? 0.24 : 0.19, "rows": rows]
        }
        let selected = summaries.first { $0["id"] as? String == workspace }
        let work: [String: Any] = ["id": workspace, "name": selected?["name"] ?? "検証室", "windowLabel": selected?["windowLabel"] ?? NSNull(),
                                   "layoutExact": !approximate, "zoomedPaneId": pcZoom ? "p1" : NSNull(), "columns": columns, "panes": panes]
        var zoomScreen: Any = NSNull()
        if let zoom {
            if zoom == "desk-hidden" {
                zoomScreen = ["tabId": zoom, "rev": "00000000000000ff", "changed": true, "stale": false, "kind": "none", "reason": "notTerminal"]
            } else if let index = (0..<7).first(where: { zoom == "desk-\(workspace)-tab\($0)" }) {
                zoomScreen = screen(zoom, index: index, isZoom: true)
            }
        }
        return ["generatedAt": now, "mycmuxConnected": true, "feedConnected": feed, "screenKind": simple ? "lines" : "cells",
                "pcActiveWorkspaceId": pc, "workspaces": summaries, "workspace": selected == nil ? NSNull() : work, "zoom": zoomScreen]
    }
}
