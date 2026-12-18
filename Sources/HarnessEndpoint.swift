import SwiftUI

enum HarnessEndpoint {
    static let defaultBase = ""
    static let missingMessage = "設定でハーネスの接続先を登録してください。"

    struct MissingConfiguration: LocalizedError {
        var errorDescription: String? { HarnessEndpoint.missingMessage }
    }

    static let key = "harness.baseURL"

    /// The saved base, or the default when nothing valid is saved.
    static func base(defaults: UserDefaults = .standard) -> String {
        if PocketStub.active { return PCStubFixture.relayBase }
        guard let saved = defaults.string(forKey: key),
              let url = try? APIClient(base: saved).baseURL else { return defaultBase }
        return url.absoluteString
    }

    /// Validate and keep a new base; returns it in its normalized form.
    @discardableResult
    static func set(_ candidate: String, defaults: UserDefaults = .standard) throws -> String {
        guard !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            defaults.removeObject(forKey: key)
            return defaultBase
        }
        let normalized = try APIClient(base: candidate).baseURL.absoluteString
        defaults.set(normalized, forKey: key)
        return normalized
    }
}

struct HarnessSettingsSection: View {
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        Section(ConnectionCopy.harnessSetting) {
            TextField(ConnectionCopy.harnessSetting, text: $draft, axis: .vertical)
                .font(.subheadline)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("harness.settings.base")
            Button("保存") { save(draft) }.accessibilityIdentifier("harness.settings.save")
            Button("接続先を解除") { save(HarnessEndpoint.defaultBase) }.accessibilityIdentifier("harness.settings.reset")
            Text("利用するハーネスのHTTPS URLを登録してください。未設定の間は接続しません。")
                .font(.footnote).foregroundStyle(.secondary)
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .onAppear { draft = HarnessEndpoint.base() }
    }

    private func save(_ candidate: String) {
        do {
            draft = try HarnessEndpoint.set(candidate)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
