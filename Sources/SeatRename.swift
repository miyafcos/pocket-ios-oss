import Foundation
import SwiftUI

/// The name of a seat is the label of its mycmux tab. The server's rule is 1-64
/// characters after trimming, with no control characters (a newline included).
enum SeatRename {
    static let maxLength = 64

    enum Check: Equatable, Sendable {
        case valid(String)
        case empty, tooLong, control

        var label: String? {
            if case .valid(let label) = self { return label }
            return nil
        }
    }

    static func check(_ raw: String) -> Check {
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.isEmpty { return .empty }
        // The server refuses Cc, Zl and Zp: control characters and the Unicode line and paragraph separators.
        let refused: Set<Unicode.GeneralCategory> = [.control, .lineSeparator, .paragraphSeparator]
        if label.unicodeScalars.contains(where: { refused.contains($0.properties.generalCategory) }) { return .control }
        if label.unicodeScalars.count > maxLength { return .tooLong }
        return .valid(label)
    }

    static func body(label: String) throws -> Data {
        guard case .valid(let value) = check(label) else { throw SeatRenameFailure.invalidLabel }
        return try JSONSerialization.data(withJSONObject: ["label": value])
    }
}

enum SeatRenameFailure: Error, Equatable, Sendable {
    case invalidLabel      // 400 labelInvalid, or refused before sending
    case notAllowed        // 404 sessionNotAllowed
    case renameFailed      // 502 renameFailed
    case unavailable       // 503, or no answer at all
    case other

    static func classify(status: Int, data: Data) -> Self {
        let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        switch (status, error) {
        case (400, "labelInvalid"): return .invalidLabel
        case (404, "sessionNotAllowed"): return .notAllowed
        case (502, "renameFailed"): return .renameFailed
        case (503, _): return .unavailable
        default: return .other
        }
    }

    /// True when the server plainly refused the name, so the old one is certainly still in place.
    /// A lost answer, a 503 or an unreadable reply may mean the PC did take the name.
    var isDefiniteRefusal: Bool {
        switch self {
        case .invalidLabel, .notAllowed, .renameFailed: true
        case .unavailable, .other: false
        }
    }

    var notice: String { Copy.renameFailure(self) }
}

struct SeatRenameReceipt: Decodable, Equatable, Sendable {
    var sessionId: String?
    var label: String
}

struct SeatRenameClient: Sendable {
    let base: String
    let session: URLSession
    let dryRun: Bool

    init(base: String, session: URLSession? = nil, arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.base = base
        dryRun = TalkLaunch.isDryRun(arguments: arguments)
        self.session = session ?? (dryRun ? TalkSession.dry : TalkSession.mutations)
    }

    /// One attempt only: a rename is a write, so a lost answer is reported, never repeated.
    /// The CSRF token is the single exception: the server refuses it before acting on anything.
    func rename(sessionID: String, label: String) async throws -> SeatRenameReceipt {
        guard Destination.validID(sessionID) else { throw SeatRenameFailure.notAllowed }
        var request = try TalkReadClient(base: base).request("talk/\(sessionID)/rename")
        request.httpMethod = "POST"
        request.httpBody = try SeatRename.body(label: label)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(try PocketCSRF.origin(base), forHTTPHeaderField: "Origin")
        if dryRun {
            request.setValue("YES", forHTTPHeaderField: "X-Pocket-Native-Dry")
            request.setValue("native-dry-only", forHTTPHeaderField: "X-Pocket-CSRF")
        } else {
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
        }
        var data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared) }
        catch { throw SeatRenameFailure.unavailable }
        if !dryRun, (response as? HTTPURLResponse)?.statusCode == 403,
           (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "csrfDenied" {
            await PocketCSRF.shared.forget(base: base)
            request.setValue(try await PocketCSRF.shared.token(base: base, session: session), forHTTPHeaderField: "X-Pocket-CSRF")
            do { (data, response) = try await session.data(for: request, delegate: PocketHTTPMetrics.shared) }
            catch { throw SeatRenameFailure.unavailable }
        }
        guard let http = response as? HTTPURLResponse else { throw SeatRenameFailure.other }
        guard (200..<300).contains(http.statusCode) else { throw SeatRenameFailure.classify(status: http.statusCode, data: data) }
        guard let receipt = try? JSONDecoder().decode(SeatRenameReceipt.self, from: data),
              case .valid(let confirmed) = SeatRename.check(receipt.label) else { throw SeatRenameFailure.other }
        return SeatRenameReceipt(sessionId: receipt.sessionId, label: confirmed)
    }
}

/// The confirmation screen: a field holding the current name, and a save that
/// stays off until the name is one the server will accept.
struct SeatRenameSheet: View {
    let current: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @FocusState private var focused: Bool

    init(current: String, onSave: @escaping (String) -> Void) {
        self.current = current
        self.onSave = onSave
        _text = State(initialValue: current)
    }

    private var check: SeatRename.Check { SeatRename.check(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(Copy.renameField, text: $text)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(save)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("talk.rename.field")
                } footer: {
                    Text(Copy.renameHint(check))
                        .foregroundStyle(check.label == nil ? Color.red : Color.secondary)
                        .accessibilityIdentifier("talk.rename.hint")
                }
            }
            .navigationTitle(Copy.renameTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Copy.renameCancel) { dismiss() }.accessibilityIdentifier("talk.rename.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(Copy.renameSave, action: save)
                        .disabled(check.label == nil)
                        .accessibilityIdentifier("talk.rename.save")
                }
            }
        }
        .presentationDetents([.medium])
        .task { focused = true }
    }

    private func save() {
        guard let label = check.label else { return }
        onSave(label)
        dismiss()
    }
}

struct TalkSeatRenameMenuItem: View {
    let pocket: PocketStore?
    let sessionID: String
    let action: () -> Void

    var body: some View {
        if let pocket {
            let seat = pocket.conversationSnapshot().seats.first { Destination.tab($0.tab) == .talk(sessionID) }
            // A seat missing from the list can still be renamed by its session; files never can.
            if seat.map({ SeatCloseTarget.isTerminal($0) }) != false {
                Button(Copy.renameMenu, systemImage: "pencil", action: action)
                    .disabled(!Destination.validID(sessionID))
                    .accessibilityIdentifier("talk.rename")
            }
        }
    }
}
