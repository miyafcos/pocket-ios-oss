import SwiftUI

struct DocumentAskBar: View {
    @Bindable var model: DocumentAsk
    @Bindable var pocket: PocketStore
    let close: () -> Void
    let sent: (DocumentAskDelivery) -> Void
    @State private var referenceExpanded = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.validationError ?? model.error ?? model.optionsError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .accessibilityIdentifier("doc.ask.error")
            }
            VStack(spacing: 6) {
                HStack(spacing: 12) {
                    Menu {
                        ForEach(DocumentAskTarget.allCases, id: \.self) { target in
                            Button(target.title) { model.select(target) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(Copy.documentAskDestination).foregroundStyle(.secondary)
                            Text(model.draft.target.title).lineLimit(1)
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color("Accent").opacity(0.10), in: Capsule())
                    }
                    .accessibilityIdentifier("doc.ask.target")
                    .accessibilityLabel(Copy.documentAskDestination)
                    .accessibilityValue(model.draft.target.title)
                    .disabled(model.sending)
                    Spacer(minLength: 0)
                    Button {
                        focused = false
                        close()
                    } label: {
                        Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                            .frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.documentAskClose)
                    .accessibilityIdentifier("doc.ask.close")
                    .disabled(model.sending)
                }
                if let agent = model.agent {
                    SeatEntrySpecPickers(agent: agent,
                                         selection: Binding(get: { model.spec }, set: { model.selectSpec($0) }),
                                         prefix: "doc.ask", compact: true)
                        .disabled(model.sending)
                } else if model.loadingOptions {
                    ProgressView(Copy.seatEntryLoading).font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(Copy.documentAskPlaceholder,
                              text: Binding(get: { model.draft.text }, set: { model.setText($0) }),
                              axis: .vertical)
                        .lineLimit(1...4).font(.body)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .background(Color(uiColor: .secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 22))
                        .focused($focused)
                        .accessibilityIdentifier("doc.ask.input")
                        .accessibilityLabel(Copy.documentAskPlaceholder)
                        .disabled(model.sending)
                    Button {
                        Task {
                            guard pocket.base == model.base else { return }
                            if let delivery = await model.send(recent: pocket.recent), pocket.base == model.base {
                                focused = false
                                sent(delivery)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up").font(.body)
                        .foregroundStyle(Color(uiColor: .label))
                        .frame(width: 44, height: 44)
                        .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                        .opacity(model.canSend || model.sending ? 1 : 0.35)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canSend)
                    .accessibilityLabel(Copy.documentAskSend)
                    .accessibilityIdentifier("doc.ask.send")
                }
                HStack(spacing: 6) {
                    if TalkLaunch.dryRun {
                        Text("DRY").font(.caption2.monospaced().bold())
                    }
                    Button { referenceExpanded.toggle() } label: {
                        HStack(spacing: 4) {
                            Text("\(Copy.documentAskReference) 成果物「\(model.reference.title)」")
                                .lineLimit(1)
                            Image(systemName: referenceExpanded ? "chevron.down" : "chevron.right")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("doc.ask.reference")
                    .accessibilityValue(referenceExpanded ? "展開" : "折りたたみ")
                }
                .font(.caption).foregroundStyle(.secondary)
                if referenceExpanded {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.reference.path).accessibilityIdentifier("doc.ask.reference.path")
                        Text(model.reference.url.absoluteString).accessibilityIdentifier("doc.ask.reference.url")
                    }
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .task {
            if pocket.overview?.rows.isEmpty != false { await pocket.refreshOverview() }
            let overview = pocket.overview
            await model.load(workspaces: overview?.rows ?? [], activeWorkspaceID: overview?.activeWorkspaceId)
        }
    }
}
