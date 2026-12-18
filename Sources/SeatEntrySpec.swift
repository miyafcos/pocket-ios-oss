import SwiftUI

/// Keeps only explicit picks. An unset or obsolete pick follows the current
/// launcher row rather than becoming a stale model flag in a new request.
struct SeatSpecSelection: Codable, Equatable {
    var model: String?
    var effort: String?

    func resolvedModel(_ agent: LaunchAgent) -> String? {
        if let model, agent.models.contains(where: { $0.value == model }) { return model }
        return agent.defaultModel
    }

    func resolvedEffort(_ agent: LaunchAgent) -> String? {
        if let effort, agent.efforts.contains(effort) { return effort }
        return agent.defaultEffort
    }
}

struct SeatEntrySpecPickers: View {
    let agent: LaunchAgent
    @Binding var selection: SeatSpecSelection
    let prefix: String
    var compact = false

    var body: some View {
        if compact {
            HStack(spacing: 16) { model; effort }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            model
            effort
        }
    }

    private var model: some View {
        let chosen = selection.resolvedModel(agent)
        let label = agent.models.first { $0.value == chosen }?.label ?? chosen
        return picker(Copy.seatEntryModel, value: label, identifier: "model",
                      choices: agent.models.map { ($0.value, $0.label) },
                      selected: chosen, showsDefault: agent.defaultModel == nil) {
            selection.model = $0
        }
    }

    private var effort: some View {
        let chosen = selection.resolvedEffort(agent)
        return picker(Copy.seatEntryEffort, value: chosen, identifier: "effort",
                      choices: agent.efforts.map { ($0, $0) },
                      selected: chosen, showsDefault: agent.defaultEffort == nil) {
            selection.effort = $0
        }
    }

    private func picker(_ title: String, value: String?, identifier: String,
                        choices: [(String, String)], selected: String?, showsDefault: Bool,
                        pick: @escaping (String?) -> Void) -> some View {
        Menu {
            if showsDefault {
                option(nil, label: Copy.seatEntryDefault, selected: selected, pick: pick)
            }
            ForEach(choices, id: \.0) { choice, label in
                option(choice, label: label, selected: selected, pick: pick)
            }
        } label: {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(.secondary)
                if !compact { Spacer() }
                Text(value ?? Copy.seatEntryDefault).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(compact ? .footnote : .subheadline)
            .padding(.vertical, compact ? 4 : 0)
        }
        .accessibilityIdentifier("\(prefix).\(identifier)")
        .accessibilityLabel(title)
        .accessibilityValue(value ?? Copy.seatEntryDefault)
    }

    private func option(_ value: String?, label: String, selected: String?,
                        pick: @escaping (String?) -> Void) -> some View {
        Button { pick(value) } label: {
            if value == selected { Label(label, systemImage: "checkmark") }
            else { Text(label) }
        }
    }
}
