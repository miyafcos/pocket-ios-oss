import SwiftUI
import UIKit

struct TalkPickerCard: View {
    let picker: TalkPicker
    let busy: Bool
    let availableHeight: CGFloat
    let key: (String) -> Void
    let row: (Int) -> Void
    let painted: () -> Void
    var body: some View {
        // The transcript can be short on a small phone with large composer text.
        // Prefer a fitting card, but let the transcript scroll its full natural
        // height when even the smallest candidate exceeds that viewport.
        if (picker.notes ?? []).count > 2 {
            TalkPickerHeightLayout(availableHeight: availableHeight) {
                ViewThatFits(in: .vertical) {
                    card(compact: false).fixedSize(horizontal: false, vertical: true)
                    ForEach([DynamicTypeSize.accessibility4, .accessibility3, .accessibility2,
                             .accessibility1, .xxxLarge, .large], id: \.self) { limit in
                        card(compact: true).dynamicTypeSize(...limit)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else { card(compact: false) }
    }
    private func card(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 10) {
            Text(picker.title ?? "").font(.headline).bold()
            Text(TalkSelectCopy.openedOnPC).font(.caption).foregroundStyle(.secondary)
            if !(picker.notes ?? []).isEmpty {
                ViewThatFits(in: .vertical) {
                    notesText.lineLimit(8).fixedSize(horizontal: false, vertical: true)
                    ScrollView(.vertical) {
                        notesText.fixedSize(horizontal: false, vertical: true)
                    }.accessibilityIdentifier("talk.picker.notes")
                }.frame(maxHeight: min(88, max(44, availableHeight - 280)))
            }
            if compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) { rowButtons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { rowButtons }
                }
            } else { rowButtons }
            if let more = picker.more {
                HStack {
                    VStack(alignment: .leading) {
                        if more.above == true { Text(TalkSelectCopy.above) }
                        if more.below == true { Text(TalkSelectCopy.below(more.text ?? "")) }
                    }.font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    arrow("up"); arrow("down")
                }
            }
            if let adjust = picker.adjust {
                HStack {
                    Text(adjust.text ?? "").font(.subheadline)
                    Spacer(minLength: 0)
                    if (adjust.keys ?? []).contains("left") { arrow("left") }
                    if (adjust.keys ?? []).contains("right") { arrow("right") }
                }
            }
            if !(picker.body ?? []).isEmpty {
                // Fit the whole terminal block at one size so its columns align.
                ViewThatFits(in: .horizontal) {
                    ForEach([14.0, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4], id: \.self) { size in
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array((picker.body ?? []).enumerated()), id: \.offset) { _, line in
                                Text(verbatim: line).font(.system(size: CGFloat(size), design: .monospaced))
                                    .fixedSize(horizontal: true, vertical: true)
                            }
                        }.fixedSize(horizontal: true, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .contain).accessibilityIdentifier("talk.picker.body")
            }
            if compact {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 4) { actionButtons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { actionButtons }
                }
            } else { actionButtons }
        }.padding(compact ? 8 : 12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("talk.picker")
            .background(TalkSelectPaintProbe(painted: painted).allowsHitTesting(false).accessibilityHidden(true))
    }
    private var rowButtons: some View {
        ForEach(Array(picker.visibleRows.enumerated()), id: \.offset) { _, item in
            Button { if let number = item.number { row(number) } } label: {
                HStack(alignment: .top, spacing: 8) {
                    Text(item.cursor == true ? "›" : " ").fontWeight(.bold)
                    if item.checked == true { Image(systemName: "checkmark").fontWeight(.semibold) }
                    Text(item.text ?? "").font(.subheadline).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(item.cursor == true ? Color.accentColor.opacity(0.16) : Color(uiColor: .tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain).disabled(busy || picker.fingerprint?.isEmpty != false)
                .accessibilityIdentifier("talk.picker.row.\(item.number ?? 0)")
                .accessibilityLabel(TalkSelectCopy.rowVoice(item.number ?? 0, text: item.text ?? "",
                                                           cursor: item.cursor == true, checked: item.checked == true))
                .accessibilityAddTraits(item.cursor == true ? .isSelected : [])
        }
    }
    private var actionButtons: some View {
        ForEach(Array((picker.actions ?? []).enumerated()), id: \.offset) { _, action in
            VStack(alignment: .leading, spacing: 3) {
                if action.prominent {
                    actionButton(action).buttonStyle(.borderedProminent)
                } else {
                    actionButton(action).buttonStyle(.bordered)
                }
                if let note = action.note {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("talk.picker.persistNote")
                }
            }
        }
    }
    private var notesText: some View {
        Text((picker.notes ?? []).joined(separator: "\n"))
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("talk.picker.notes.text")
    }
    private func actionButton(_ action: TalkPicker.Action) -> some View {
        Button(action.title) { if let value = action.key { key(value) } }
            .disabled(busy || !picker.offers(action.key ?? "") || picker.fingerprint?.isEmpty != false)
            .accessibilityIdentifier("talk.picker.key.\(action.key ?? "")")
            .accessibilityLabel(action.voice)
    }
    private func arrow(_ value: String) -> some View {
        Button(TalkSelectCopy.keyName(value)) { key(value) }
            .buttonStyle(.bordered).frame(minWidth: 44, minHeight: 44)
            .disabled(busy || !picker.offers(value) || picker.fingerprint?.isEmpty != false)
            .accessibilityIdentifier("talk.picker.arrow.\(value)")
            .accessibilityLabel(TalkSelectCopy.voice(TalkSelectCopy.keyMeaning(value), key: value, persists: false))
    }
}

/// Propose the viewport to ViewThatFits without clipping its fallback's reported
/// height. Only the notes inside the card have a maximum height.
private struct TalkPickerHeightLayout: SwiftUI.Layout {
    let availableHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: max(44, availableHeight))) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                             proposal: ProposedViewSize(width: bounds.width, height: max(44, availableHeight)))
    }
}

extension TalkPendingQuestion {
    enum DialogMatch: Equatable {
        case withoutCursor
        case selected(question: Int, option: Int)
    }

    /// A terminal can show just the tail of a question. Require a complete
    /// numbered option plus its description or the prompt, never a shared "Yes".
    func dialogMatch(_ lines: [String]) -> DialogMatch? {
        let rows = lines.enumerated().compactMap { index, line -> (index: Int, number: Int, label: String)? in
            guard let match = line.wholeMatch(of: /^\s*[❯›>]?\s*([0-9]{1,3})[.)]\s+(.+?)\s*$/),
                  let number = Int(match.1) else { return nil }
            return (index, number, String(match.2))
        }
        guard let first = rows.first else { return nil }
        // Wrapping can break a sentence in the middle of a word or at a space.
        let preceding = lines[..<first.index].joined().filter { !$0.isWhitespace }
        func matchesPrompt(_ question: Question) -> Bool {
            let prompt = (question.question ?? "").filter { !$0.isWhitespace }
            return !prompt.isEmpty && preceding.hasSuffix(prompt)
        }
        var matches = (questions ?? []).enumerated().filter { _, question in
            let options = question.options ?? []
            var confirmed = matchesPrompt(question)
            guard options.indices.contains(first.number - 1) else { return false }
            for (offset, row) in rows.enumerated() {
                guard row.number == first.number + offset else { return false }
                if row.number == options.count + 1 && row.label == "Type something else" && offset == rows.count - 1 { break }
                guard options.indices.contains(row.number - 1) else { return false }
                let option = options[row.number - 1]
                guard !row.label.isEmpty, row.label == option.label?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
                let detail = (option.description ?? "").filter { !$0.isWhitespace }
                if !confirmed && !detail.isEmpty {
                    let end = offset + 1 < rows.count ? rows[offset + 1].index : lines.count
                    confirmed = lines[(row.index + 1)..<end].joined().filter { !$0.isWhitespace }.hasPrefix(detail)
                }
            }
            return confirmed
        }
        guard !matches.isEmpty else { return nil }
        // A cursor outside the numbered choices must not disappear with the raw lines.
        let cursors = lines.indices.filter { lines[$0].prefixMatch(of: /^\s*[❯›]/) != nil }
        guard let cursor = cursors.first else { return .withoutCursor }
        guard cursors.count == 1, let row = rows.first(where: { $0.index == cursor }) else { return nil }
        // The same descriptions can occur under different prompts.
        if matches.count > 1 { matches = matches.filter { matchesPrompt($0.element) } }
        guard matches.count == 1, let match = matches.first,
              row.number <= (match.element.options ?? []).count else { return nil }
        return .selected(question: match.offset, option: row.number - 1)
    }
}

/// Keep the tap tied to the question and cursor that were on screen.
struct TalkDialogChoice: Equatable, Sendable {
    let pending: TalkPendingQuestion
    let question: Int
    let option: Int
    let count: Int
    let label: String

    init?(_ pending: TalkPendingQuestion?, dialog: TalkDialog?, match: TalkPendingQuestion.DialogMatch?) {
        guard let pending, let questions = pending.questions,
              case let .selected(question, option) = match, questions.indices.contains(question),
              questions[question].multiSelect == false, let options = questions[question].options,
              options.indices.contains(option), let label = options[option].label, !label.isEmpty,
              let dialog, dialog.fingerprint?.isEmpty == false,
              dialog.offers("enter") else { return nil }
        self.pending = pending; self.question = question; self.option = option
        self.label = label; count = options.count
    }
    struct Move {
        let choice: TalkDialogChoice
        let destination: Int
        var key: String { destination > choice.option ? "down" : "up" }
        var steps: Int { abs(destination - choice.option) }
        func expected(after step: Int) -> TalkPendingQuestion.DialogMatch {
            .selected(question: choice.question, option: choice.option + (destination > choice.option ? step : -step))
        }
    }
    func move(to index: Int) -> Move? {
        guard (0..<count).contains(index), index != option else { return nil }
        return Move(choice: self, destination: index)
    }
}

enum TalkDialogAction: Sendable {
    case key(String)
    case move(TalkDialogChoice, to: Int)
    case answer(TalkDialogChoice)
}

struct TalkSelectionFallbackCard: View {
    let dialog: TalkDialog?
    let pending: TalkPendingQuestion?
    let busy: Bool
    let enterArmed: Bool
    let availableHeight: CGFloat
    let key: (TalkDialogAction) -> Void
    let openPC: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var dialogLineHeight: CGFloat = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular).lineHeight
    @Environment(\.displayScale) private var displayScale
    // One physical pixel keeps AX's converted frame above 44 pt after rounding.
    private var halfPixel: CGFloat { 0.5 / displayScale }

    var body: some View {
        let match = pending?.dialogMatch(dialog?.lines ?? [])
        let choice = TalkDialogChoice(pending, dialog: dialog, match: match)
        TalkPickerHeightLayout(availableHeight: availableHeight) {
            ViewThatFits(in: .vertical) {
                card(compact: false, match: match, choice: choice).fixedSize(horizontal: false, vertical: true)
                card(compact: true, match: match, choice: choice).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func card(compact: Bool, match: TalkPendingQuestion.DialogMatch?, choice: TalkDialogChoice?) -> some View {
        let gap: CGFloat = choice == nil ? 2 : 4
        return VStack(alignment: .leading, spacing: compact ? gap : 10) {
            if let pending {
                VStack(alignment: .leading, spacing: compact ? gap : 6) {
                    Text(TalkSelectCopy.pendingTitle).font(.headline)
                    if dialog == nil {
                        Text(TalkSelectCopy.pendingHint).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array((pending.questions ?? []).enumerated()), id: \.offset) { questionIndex, question in
                        if let header = question.header, !header.isEmpty {
                            Text(header).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(question.question ?? "").font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                        if question.multiSelect == true {
                            Text("複数選択できます").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(Array((question.options ?? []).enumerated()), id: \.offset) { optionIndex, option in
                            let id = "talk.pending.option.\(questionIndex).\(optionIndex)"
                            if let choice, choice.question == questionIndex, let dialog {
                                choiceButton(option, index: optionIndex, identifier: id, choice: choice,
                                             dialog: dialog, compact: compact)
                            } else {
                                pendingOption(option, identifier: id,
                                              selected: match == .selected(question: questionIndex, option: optionIndex),
                                              compact: compact)
                            }
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityIdentifier("talk.pending")
            }
            if let dialog {
                VStack(alignment: .leading, spacing: compact ? gap : 8) {
                    if match == nil {
                        Text(pending == nil ? TalkSelectCopy.dialogTitle : TalkSelectCopy.terminalTitle).font(.headline).accessibilitySortPriority(3)
                    }
                    if match == nil || match == .withoutCursor {
                        Text(TalkSelectCopy.dialogHint).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).accessibilitySortPriority(2)
                    }
                    if match == nil, !(dialog.lines ?? []).isEmpty {
                        GeometryReader { viewport in
                            ScrollView([.horizontal, .vertical]) {
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array((dialog.lines ?? []).enumerated()), id: \.offset) { index, line in
                                        Text(verbatim: line).font(.system(.caption2, design: .monospaced))
                                            .fixedSize(horizontal: true, vertical: true).textSelection(.enabled)
                                            .frame(height: dialogLineHeight, alignment: .leading)
                                            .accessibilityIdentifier("talk.dialog.line.\(index)")
                                    }
                                }.frame(minWidth: viewport.size.width, alignment: .bottomLeading)
                            }.defaultScrollAnchor(.bottomLeading)
                                .id(dialog.fingerprint)
                                .accessibilityIdentifier("talk.dialog.lines")
                        }.frame(height: dialogLineHeight * CGFloat(min((dialog.lines ?? []).count, 8)))
                    }
                    if let choice {
                        Button { key(.answer(choice)) } label: {
                            Text(TalkSelectCopy.sendChoice(choice.label))
                                .font(.headline).multilineTextAlignment(.center)
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 30).padding(.vertical, halfPixel)
                        }.buttonStyle(.borderedProminent).disabled(busy)
                            .accessibilityIdentifier("talk.pending.answer")
                        if (choice.pending.questions?.count ?? 0) > 1 {
                            HStack(spacing: 6) {
                                dialogKey("left", dialog)
                                dialogKey("right", dialog)
                            }
                        }
                        HStack(spacing: 8) {
                            dialogKey("esc", dialog)
                            pcButton(paired: true)
                        }
                    } else {
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                ForEach(["up", "down", "left", "right"], id: \.self) { dialogKey($0, dialog) }
                            }
                            HStack(spacing: 6) {
                                dialogKey("esc", dialog)
                                dialogKey("tab", dialog)
                                dialogKey("enter", dialog)
                            }
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityIdentifier("talk.dialog")
            }
            if choice == nil { pcButton(paired: false) }
        }.padding(compact ? 6 : 12).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .contain)
    }
    private func pcButton(paired: Bool) -> some View {
        Button(action: openPC) {
            let label = Label("PC の画面", systemImage: "display")
            Group {
                if paired {
                    ViewThatFits(in: .horizontal) {
                        label.fixedSize()
                        label.labelStyle(.titleOnly)
                    }.font(.subheadline).frame(minWidth: 0, maxWidth: .infinity)
                } else { label }
            }.frame(minHeight: 30).padding(.vertical, halfPixel)
        }.buttonStyle(.bordered)
            .accessibilityIdentifier("talk.selection.pc")
    }
    private func choiceHeading(_ label: String, selected: Bool) -> some View {
        let title = Text(label).font(PocketType.text.bold())
        let badge = Text(TalkSelectCopy.pcSelected).font(.caption2.bold()).foregroundStyle(.tint)
            .padding(.horizontal, 6).padding(.vertical, 2).background(.tint.opacity(0.12), in: Capsule())
        return Group {
            if selected {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { title; Spacer(minLength: 0); badge }
                    VStack(alignment: .leading, spacing: 4) { title; badge }
                }
            } else { title }
        }
    }
    private func choiceButton(_ option: TalkPendingQuestion.Option, index: Int, identifier: String,
                              choice: TalkDialogChoice, dialog: TalkDialog, compact: Bool) -> some View {
        let selected = choice.option == index
        let enabled = choice.move(to: index).map { dialog.offers($0.key) } ?? selected
        let label = option.label ?? "", detail = option.description ?? ""
        let shape = RoundedRectangle(cornerRadius: 10)
        return Button {
            if !selected { key(.move(choice, to: index)) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    choiceHeading(label, selected: selected)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }.padding(.horizontal, 10).padding(.vertical, compact ? 6 : 10)
                .frame(minHeight: 44).padding(.vertical, halfPixel)
                .background(Color(uiColor: .tertiarySystemBackground), in: shape)
                .overlay {
                    if selected { shape.strokeBorder(.tint, lineWidth: 2) }
                }
                .overlay(alignment: .leading) {
                    if TalkSelectCopy.isRecommended(label) {
                        Capsule().fill(.tint).frame(width: 3).padding(.vertical, 6).padding(.leading, selected ? 4 : 0)
                    }
                }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(busy || !enabled)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel([label, detail].filter { !$0.isEmpty }.joined(separator: "。"))
            .accessibilityValue(selected ? TalkSelectCopy.pcSelected : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func pendingOption(_ option: TalkPendingQuestion.Option, identifier: String,
                               selected: Bool, compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: 3) {
            TalkPendingOptionLabel(label: option.label ?? "", detail: option.description ?? "",
                                   identifier: identifier, selected: selected)
            if selected {
                Text(TalkSelectCopy.pcSelected).font(.caption.bold())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.tint.opacity(0.15), in: Capsule())
                    .accessibilityHidden(true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, compact ? 6 : 8)
            .background(Color(uiColor: .tertiarySystemBackground), in: shape)
            .overlay {
                if selected { shape.strokeBorder(.tint, lineWidth: 2).accessibilityHidden(true) }
            }
            .overlay(alignment: .leading) {
                if TalkSelectCopy.isRecommended(option.label ?? "") {
                    Capsule().fill(.tint).frame(width: 3).padding(.vertical, 6)
                        .padding(.leading, selected ? 4 : 0).accessibilityHidden(true)
                }
            }
    }
    @ViewBuilder private func dialogKey(_ value: String, _ dialog: TalkDialog) -> some View {
        // Older replies can omit the list. Keep their disabled controls, but never add to an explicit list.
        if dialog.keys == nil || dialog.offers(value) { keyButton(value, dialog) }
    }
    private func keyButton(_ value: String, _ dialog: TalkDialog) -> some View {
        let confirming = value == "enter" && enterArmed
        return Button { key(.key(value)) } label: {
            Group {
                if value == "esc" {
                    ViewThatFits(in: .horizontal) {
                        Text(TalkSelectCopy.action(TalkSelectCopy.close, key: value)).fixedSize()
                        Text(TalkSelectCopy.keyName(value)).lineLimit(1).minimumScaleFactor(0.7)
                    }.font(.subheadline)
                } else {
                    Text(TalkSelectCopy.keyName(value)).font(.subheadline.monospaced())
                        .lineLimit(1).minimumScaleFactor(0.4).opacity(confirming ? 0 : 1)
                }
            }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 30).padding(.vertical, halfPixel)
                .overlay {
                    // Keep the key's hit target fixed for the second tap.
                    if confirming {
                        ViewThatFits(in: .vertical) {
                            Text(TalkSelectCopy.confirmClear).fixedSize(horizontal: false, vertical: true)
                            Text(TalkSelectCopy.confirmAgain).lineLimit(1).minimumScaleFactor(0.5)
                        }.font(.caption2).multilineTextAlignment(.center)
                    }
                }
        }.buttonStyle(.bordered)
            .disabled(busy || !dialog.offers(value) || (value == "enter" && dialog.fingerprint?.isEmpty != false))
            .accessibilityIdentifier("talk.dialog.key." + value)
            .accessibilityLabel(TalkSelectCopy.dialogKeyLabel(value, enterArmed: enterArmed))
            .accessibilityHint(TalkSelectCopy.dialogKeyHint(value, enterArmed: enterArmed))
            .accessibilitySortPriority(value == "esc" ? 1 : 0)
    }
}

/// SwiftUI drops the disabled trait on static text; UIKit exposes it explicitly.
private struct TalkPendingOptionLabel: UIViewRepresentable {
    let label: String
    let detail: String
    let identifier: String
    let selected: Bool
    func makeUIView(context: Context) -> UILabel {
        let view = UILabel()
        view.numberOfLines = 0
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = true
        view.accessibilityTraits = [.staticText, .notEnabled]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ uiView: UILabel, context: Context) {
        let parts = [label, detail].filter { !$0.isEmpty }
        let text = NSMutableAttributedString(string: "")
        if !label.isEmpty {
            let nameFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: uiView.traitCollection)
            let nameDescriptor = nameFont.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.bold.rawValue]])
            text.append(NSAttributedString(string: label, attributes: [
                .font: UIFont(descriptor: nameDescriptor, size: 0),
                .foregroundColor: UIColor.label]))
        }
        if !detail.isEmpty {
            text.append(NSAttributedString(string: (label.isEmpty ? "" : "\n") + detail, attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: uiView.traitCollection),
                .foregroundColor: UIColor.secondaryLabel]))
        }
        uiView.attributedText = text
        uiView.accessibilityLabel = parts.joined(separator: "。")
        uiView.accessibilityValue = selected ? TalkSelectCopy.pcSelected : nil
        uiView.accessibilityIdentifier = identifier
        uiView.accessibilityTraits = [.staticText, .notEnabled]
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}
