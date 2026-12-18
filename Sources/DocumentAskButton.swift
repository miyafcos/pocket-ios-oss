import SwiftUI

/// File readers anywhere in the sheet's navigation stack hand the route to
/// the sheet owner, which opens it only after SwiftUI reports dismissal.
typealias DocumentAskTalkRoute = @MainActor @Sendable () -> Void

struct DocumentAskSheetTalk: Sendable {
    let openAfterDismissal: @MainActor @Sendable (@escaping DocumentAskTalkRoute) -> Void
}

private struct DocumentAskSheetTalkKey: EnvironmentKey {
    static let defaultValue: DocumentAskSheetTalk? = nil
}

extension EnvironmentValues {
    var documentAskSheetTalk: DocumentAskSheetTalk? {
        get { self[DocumentAskSheetTalkKey.self] }
        set { self[DocumentAskSheetTalkKey.self] = newValue }
    }
}

extension View {
    func documentAsk(_ reference: DocumentAskReference?) -> some View {
        modifier(DocumentAskButton(reference: reference))
    }
    func documentAskFromToolbar(_ reference: DocumentAskReference?, open: Binding<Bool>) -> some View {
        modifier(DocumentAskButton(reference: reference, floating: false, toolbarOpen: open))
    }
}

extension DocumentAskDelivery {
    @MainActor func present(from sender: DocumentAsk, current: DocumentAsk?, close: () -> Void,
                            notify: (String, Destination) -> Void, openTalk: (Destination) -> Void) {
        // The receipt belongs to the reader. Only dismiss the draft that was sent.
        if let current, current.base == sender.base, current.reference.id == sender.reference.id,
           current.draft.revision == sender.draft.revision { close() }
        switch self {
        case .notice(let message, let destination): notify(message, destination)
        case .launch(let id): openTalk(.launchTalk(id))
        }
    }
}

private struct DocumentAskNotice: Identifiable {
    let id = UUID()
    let text: String
    let destination: Destination
}

/// The button stays outside ReaderChrome. The open bar reserves space below
/// the reader, so the document remains scrollable while an instruction is typed.
private struct DocumentAskButton: ViewModifier {
    let reference: DocumentAskReference?
    var floating = true
    var toolbarOpen: Binding<Bool>? = nil
    @Environment(PocketStore.self) private var pocket
    @Environment(\.documentAskSheetTalk) private var sheetTalk
    @State private var model: DocumentAsk?
    @State private var notice: DocumentAskNotice?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                if floating, let reference, model == nil {
                    Button {
                        model = DocumentAsk(reference: reference, base: pocket.base)
                    } label: {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(Color("Accent"), in: Circle())
                            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("doc.ask")
                    .accessibilityLabel(Copy.documentAsk)
                    .padding(16)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let model {
                    DocumentAskBar(model: model, pocket: pocket, close: {
                        self.model = nil; toolbarOpen?.wrappedValue = false
                    }, sent: { delivery in
                        delivery.present(from: model, current: self.model, close: {
                            self.model = nil; toolbarOpen?.wrappedValue = false
                        }, notify: { message, destination in
                            notice = DocumentAskNotice(text: message, destination: destination)
                        }, openTalk: openTalk)
                    })
                }
            }
            .overlay(alignment: .top) {
                if let notice {
                    VStack(spacing: 8) {
                        Text(notice.text).accessibilityIdentifier("doc.ask.notice")
                        Button(Copy.documentAskOpenTalk) {
                            openTalk(notice.destination)
                            self.notice = nil
                        }
                        .accessibilityIdentifier("doc.ask.openTalk")
                    }
                    .font(.footnote).padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 16).padding(.top, 44)
                }
            }
            .onChange(of: reference?.id) {
                // A link in the still-interactive reader can open another document.
                // Its instruction must use the newly opened document's reference.
                model = nil; toolbarOpen?.wrappedValue = false
            }
            .onChange(of: pocket.base) {
                model = nil; notice = nil; toolbarOpen?.wrappedValue = false
            }
            .onChange(of: toolbarOpen?.wrappedValue) { _, open in
                if open == true, let reference { model = DocumentAsk(reference: reference, base: pocket.base) }
                else if open == false { model = nil }
            }
            .task(id: notice?.id) {
                guard notice != nil else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                notice = nil
            }
    }

    private func openTalk(_ destination: Destination) {
        let pocket = pocket
        let base = pocket.base
        let open: DocumentAskTalkRoute = {
            guard pocket.base == base else { return }
            pocket.navigationPath = [destination]
        }
        if let sheetTalk { sheetTalk.openAfterDismissal(open) }
        else { open() }
    }
}
