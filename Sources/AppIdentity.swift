import SwiftUI

enum AppIdentity {
    static func mark(_ raw: String?) -> String {
        switch raw?.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "claude", "claude code", "claude-code", "claude-handoff": "CC"
        case "codex", "codex-handoff", "openai-codex": "CX"
        case "claude-codex", "claude-codex-open": "HX"
        case "grok", "grok build": "G"
        case "agy", "antigravity": "AG"
        case "shell", "none", "端末": "shell"
        default: "?"
        }
    }
    static func name(_ mark: String) -> String {
        switch mark {
        case "CC": "Claude Code"
        case "CX": "Codex"
        case "HX": "claude-codex"
        case "G": "Grok"
        case "AG": "Antigravity"
        case "shell": "端末"
        default: "エージェント"
        }
    }
    static func asset(_ mark: String) -> String {
        switch mark {
        case "CC": "AppClaude"
        case "CX": "AppCodex"
        case "HX": "AppHybrid"
        case "G": "AgentGrok"
        case "AG": "AppAntigravity"
        default: "AgentUnknown"
        }
    }
    static func model(_ raw: String, mark: String? = nil) -> String {
        guard mark != "AG" else { return raw }
        let names = ["claude-opus-5-5": "Opus 5.5", "claude-sonnet-5-5": "Sonnet 5.5",
                     "claude-haiku-5-5": "Haiku 5.5", "claude-fable-5-1": "Fable 5.1",
                     "claude-opus-5": "Opus 5", "claude-sonnet-5": "Sonnet 5",
                     "claude-fable-5": "Fable 5", "claude-haiku-4-5-20251001": "Haiku 4.5",
                     "gpt-6.1-sol": "GPT-6.1 Sol", "gpt-6-astra": "GPT-6 Astra"]
        return names[raw] ?? raw
    }
    static func metadata(_ status: TalkSessionStatus?, mark: String? = nil) -> String {
        [status?.model.map { model($0, mark: mark) }, status?.effort]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
    }
    static func metadata(for row: SessionRow?) -> String {
        guard let row else { return "" }
        return metadata(row.sessionStatus, mark: SessionPreview.agentMark(row))
    }
}

/// What a Claude Code seat can switch to from its header (a pull-down for the
/// model and effort). The same names as the
/// server's `_CLAUDE_MODELS` / `_CLAUDE_EFFORTS`. The server keeps the switch to
/// that seat: Claude saves `/model x` and `/effort y` as the PC's default for new
/// seats, and the server puts that default back (claude_default_guard.py).
enum ClaudeSeatSpec {
    struct Model: Hashable { let alias: String; let name: String }
    static let models = [Model(alias: "fable", name: "Fable"), Model(alias: "opus", name: "Opus"),
                         Model(alias: "sonnet", name: "Sonnet"), Model(alias: "haiku", name: "Haiku")]
    static let efforts = ["low", "medium", "high", "xhigh", "max"]

    /// "claude-opus-5-5", "opus" and "opus[1m]" are all Opus.
    static func modelAlias(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
        return models.first { raw == $0.alias || raw.hasPrefix($0.alias + "[") || raw.hasPrefix("claude-\($0.alias)") }?.alias
    }
    static func modelCommand(_ alias: String) -> String? {
        models.contains { $0.alias == alias } ? "/model \(alias)" : nil
    }
    static func effortCommand(_ effort: String) -> String? {
        efforts.contains(effort) ? "/effort \(effort)" : nil
    }
}

/// Lies over the header line (which keeps its own text for reading and for the
/// UI tests) and opens the switch as a pull-down menu.
struct TalkSpecMenu: View {
    let store: TalkStore
    var body: some View {
        let model = ClaudeSeatSpec.modelAlias(store.snapshot?.sessionStatus?.model)
        let effort = store.snapshot?.sessionStatus?.effort
        let allowed = store.canSwitchSpec
        Menu {
            Section("モデル") {
                ForEach(ClaudeSeatSpec.models, id: \.alias) { item in
                    choice(item.name, checked: item.alias == model, allowed: allowed,
                           command: ClaudeSeatSpec.modelCommand(item.alias))
                }
            }
            Section("考える深さ") {
                ForEach(ClaudeSeatSpec.efforts, id: \.self) { item in
                    choice(item, checked: item == effort, allowed: allowed,
                           command: ClaudeSeatSpec.effortCommand(item))
                }
            }
            Section {
                Text(store.specMenuHint)
            }
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .accessibilityLabel("モデルと考える深さを切り替える")
        .accessibilityIdentifier("talk.spec")
    }
    @ViewBuilder private func choice(_ name: String, checked: Bool, allowed: Bool, command: String?) -> some View {
        let displayed = store.keyboardTarget
        Button {
            guard !checked, let command else { return }
            Task { await store.switchSpec(command, target: displayed) }
        } label: {
            if checked { Label(name, systemImage: "checkmark") } else { Text(name) }
        }
        .disabled(!allowed)
    }
}

struct AppIdentityMark: View {
    let mark: String
    var size: CGFloat = 44
    var body: some View {
        Group {
            if mark == "shell" {
                Image(systemName: "terminal").font(.system(size: size * 0.5)).frame(width: size, height: size)
            } else {
                Image(AppIdentity.asset(mark)).renderingMode(["CC", "CX", "HX", "AG"].contains(mark) ? .original : .template)
                    .resizable().scaledToFit().foregroundStyle(.primary)
                    .frame(width: size, height: size)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: size * 0.22))
        .overlay(RoundedRectangle(cornerRadius: size * 0.22).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

struct AppIdentityLine: View {
    let tab: SessionRow
    var launchTarget: String? = nil
    var activityStatus: Text? = nil
    var body: some View {
        let mark = SessionPreview.agentMark(tab, launchTarget: launchTarget)
        LaunchFlow(spacing: activityStatus == nil ? 6 : 4) {
            if let activityStatus {
                activityStatus.fixedSize(horizontal: false, vertical: true).activityRowPart("status")
            }
            Text(AppIdentity.name(mark)).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                .activityRowPart("tool")
            metadata(mark)
        }
        .font(.caption).foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([AppIdentity.name(mark), AppIdentity.metadata(tab.sessionStatus, mark: mark)].filter { !$0.isEmpty }.joined(separator: "、"))
        .accessibilityIdentifier("session.identity")
    }
    @ViewBuilder private func metadata(_ mark: String) -> some View {
        if let model = tab.sessionStatus?.model, !model.isEmpty {
            Text(AppIdentity.model(model, mark: mark)).fixedSize(horizontal: false, vertical: true)
                .activityRowPart("model")
        }
        if let effort = tab.sessionStatus?.effort, !effort.isEmpty {
            Text(effort).fontWeight(.semibold).padding(.horizontal, 5).padding(.vertical, activityStatus == nil ? 1 : 0)
                .background(Color.primary.opacity(0.07), in: Capsule()).fixedSize(horizontal: false, vertical: true)
                .activityRowPart("effort")
        }
    }
}
