import Foundation
import Observation

/// The exact reference appended by both document readers.
struct DocumentAskReference: Equatable, Sendable {
    let id: String
    let title: String
    let path: String
    let url: URL

    static func hub(_ item: HubItem, url: URL) -> Self {
        Self(id: "hub:" + item.i, title: item.t, path: HubShareText.windowsPath(item.p), url: url)
    }
    static func file(path: String, url: URL) -> Self {
        Self(id: "file:" + path, title: FileOpen.name(path), path: path, url: url)
    }
    var lines: String { HubShareText.lines(title: title, path: path, url: url) }
    func message(_ instruction: String) -> String { instruction + "\n\n" + lines }
}

enum DocumentAskTarget: Codable, CaseIterable, Hashable, Sendable {
    case harness, claude, codex

    var launchTarget: String? {
        switch self {
        case .harness: nil
        case .claude: "claude"
        case .codex: "codex"
        }
    }
    var title: String {
        switch self {
        case .harness: Copy.documentAskHarness
        case .claude: Copy.documentAskClaude
        case .codex: Copy.documentAskCodex
        }
    }
}

struct DocumentAskSelection: Codable, Equatable {
    var target: DocumentAskTarget = .claude
    var specs: [DocumentAskTarget: SeatSpecSelection] = [:]
}

struct DocumentAskDraft: Codable, Equatable {
    var text = ""
    var selection: DocumentAskSelection
    var revision: UUID?

    var target: DocumentAskTarget { selection.target }

    init(text: String = "", selection: DocumentAskSelection = .init()) {
        self.text = text
        self.selection = selection
    }

    private enum CodingKeys: String, CodingKey { case text, selection, target, revision }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decodeIfPresent(String.self, forKey: .text) ?? ""
        revision = try values.decodeIfPresent(UUID.self, forKey: .revision)
        selection = (try? values.decode(DocumentAskSelection.self, forKey: .selection))
            // A legacy .seat no longer decodes, but its text must survive. The
            // legacy .harness is still the same route and keeps its selection.
            ?? .init(target: (try? values.decode(DocumentAskTarget.self, forKey: .target)) ?? .claude)
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(text, forKey: .text)
        try values.encodeIfPresent(revision, forKey: .revision)
        try values.encode(selection, forKey: .selection)
    }
}

/// Production drafts survive dismissal and relaunch. DRY drafts stay in memory,
/// as the existing talk composer does; tests can supply their own defaults suite.
@MainActor @Observable final class DocumentAskDrafts {
    static let live = DocumentAskDrafts(defaults: .standard)
    static let dry = DocumentAskDrafts(defaults: nil)
    static var current: DocumentAskDrafts { TalkLaunch.dryRun ? dry : live }
    private let defaults: UserDefaults?
    @ObservationIgnored private var memory: [String: Data] = [:]
    fileprivate var sending = Set<String>()

    init(defaults: UserDefaults?) { self.defaults = defaults }
    fileprivate func key(_ id: String, base: String) -> String { "document.ask.draft:\(base):\(id)" }
    private func selectionKey(_ base: String) -> String { "document.ask.selection:\(base)" }

    private func load<T: Decodable>(_ key: String) -> T? {
        guard let data = defaults?.data(forKey: key) ?? memory[key] else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func save<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        if let defaults { defaults.set(data, forKey: key) }
        else { memory[key] = data }
    }
    func load(_ id: String, base: String) -> DocumentAskDraft? { load(key(id, base: base)) }
    func save(_ draft: DocumentAskDraft, id: String, base: String) { save(draft, key: key(id, base: base)) }
    func lastSelection(base: String) -> DocumentAskSelection { load(selectionKey(base)) ?? .init() }
    func remember(_ selection: DocumentAskSelection, base: String) { save(selection, key: selectionKey(base)) }
    func clear(_ id: String, base: String) {
        let key = key(id, base: base)
        if let defaults { defaults.removeObject(forKey: key) }
        else { memory.removeValue(forKey: key) }
    }
}

enum DocumentAskResult {
    static func message(_ result: String?, target: String) throws -> String {
        switch result {
        case "delivered": Copy.documentAskDelivered(target)
        case "reserved": Copy.documentAskReserved(target)
        default: throw TalkWriteError.uncertain
        }
    }
}

enum DocumentAskDelivery {
    case launch(UUID)
    case notice(String, Destination)
}

/// The harness still starts its own room and offers to open it from a receipt.
struct DocumentAskClient: Sendable {
    var harnessBase = HarnessEndpoint.base()
    var arguments = ProcessInfo.processInfo.arguments

    @MainActor func sendReceipt(_ text: String) async throws -> (result: String?, destination: Destination) {
        guard !harnessBase.isEmpty else { throw HarnessEndpoint.MissingConfiguration() }
        let started = try await HermesClient(base: harnessBase, arguments: arguments).startRoom(text: text)
        var room = HermesRoom(id: started.sessionId, isRoot: true, lastActive: Date().timeIntervalSince1970)
        room.pendingTitle = HermesRoom.openingTitle(text)
        HermesHandoff.shared.hold(roomID: started.sessionId, text: text, images: [], turnID: started.turnId)
        return ("delivered", .hermesRoom(room))
    }
}

@MainActor @Observable final class DocumentAsk {
    let reference: DocumentAskReference
    let base: String
    private(set) var draft: DocumentAskDraft
    private(set) var sending = false
    private(set) var error: String?
    @ObservationIgnored private let drafts: DocumentAskDrafts
    @ObservationIgnored private let launcher: LaunchStore
    @ObservationIgnored private let launchClient: LaunchClient
    @ObservationIgnored private let launchTalks: LaunchTalks

    init(reference: DocumentAskReference, base: String, drafts: DocumentAskDrafts? = nil,
         launchClient: LaunchClient? = nil, launchTalks: LaunchTalks? = nil) {
        self.reference = reference
        self.base = base
        let drafts = drafts ?? .current
        self.drafts = drafts
        draft = drafts.load(reference.id, base: base) ?? .init(selection: drafts.lastSelection(base: base))
        let client = launchClient ?? LaunchClient(base: base)
        self.launchClient = client
        launcher = LaunchStore(base: base, client: client)
        self.launchTalks = launchTalks ?? .shared
    }

    func load(workspaces: [Workspace], activeWorkspaceID: String?) async {
        await launcher.load(workspaces: workspaces, activeWorkspaceID: activeWorkspaceID)
    }

    var agent: LaunchAgent? {
        guard let target = draft.target.launchTarget else { return nil }
        return launcher.agents.first { $0.target == target && $0.acceptsSpec }
    }
    var loadingOptions: Bool { draft.target != .harness && launcher.menu == nil }
    var optionsError: String? {
        guard draft.target != .harness, !loadingOptions else { return nil }
        if agent == nil { return Copy.seatEntryMenuFailed }
        if launcher.request.workspaceID.isEmpty || launcher.request.cwd.isEmpty {
            return Copy.seatEntryWorkspaceMissing
        }
        return nil
    }
    var spec: SeatSpecSelection { draft.selection.specs[draft.target] ?? .init() }
    private var normalizedMessage: String { TalkSendText.normalize(reference.message(draft.text)) }
    var validationError: String? {
        let normalized = TalkSendText.normalize(draft.text)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return TalkSendText.lengthNotice(normalizedMessage)
    }
    private var draftKey: String { drafts.key(reference.id, base: base) }
    var canSend: Bool {
        !sending && !drafts.sending.contains(draftKey)
            && !TalkSendText.normalize(draft.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && validationError == nil && optionsError == nil && !loadingOptions
    }
    func setText(_ text: String) {
        guard !sending else { return }
        draft.text = text
        saveDraft()
    }
    private func saveDraft() {
        draft.revision = UUID()
        drafts.save(draft, id: reference.id, base: base)
    }
    func select(_ target: DocumentAskTarget) {
        guard !sending else { return }
        error = nil
        draft.selection.target = target
        saveSelection()
    }
    func selectSpec(_ spec: SeatSpecSelection) {
        guard !sending, draft.target.launchTarget != nil else { return }
        error = nil
        draft.selection.specs[draft.target] = spec
        saveSelection()
    }
    private func saveSelection() {
        saveDraft()
        drafts.remember(draft.selection, base: base)
    }

    func send(recent: RecentSeats,
              deliverToHarness: @MainActor (String) async throws -> (result: String?, destination: Destination) = {
                  try await DocumentAskClient().sendReceipt($0)
              }) async -> DocumentAskDelivery? {
        // A reopened bar can edit a new draft, but cannot resubmit a pending or cleared one.
        guard canSend, drafts.load(reference.id, base: base) == draft else { return nil }
        drafts.sending.insert(draftKey)
        sending = true; error = nil
        defer { sending = false; drafts.sending.remove(draftKey) }
        let message = normalizedMessage
        do {
            let delivery: DocumentAskDelivery
            if draft.target == .harness {
                let receipt = try await deliverToHarness(message)
                delivery = .notice(try DocumentAskResult.message(receipt.result, target: draft.target.title),
                                   receipt.destination)
            } else {
                guard let agent else { return nil }
                // Load used the launcher's initial workspace and presets. Only
                // the agent, its spec, and the background placement change here.
                var request = launcher.request
                request.target = agent.target
                request.model = spec.resolvedModel(agent) ?? ""
                request.effort = spec.resolvedEffort(agent) ?? ""
                request.placement = .behind
                _ = try request.body(for: agent)
                let room = try launchTalks.start(base: base, request: request, agent: agent, recent: recent,
                                                 firstMessage: message, client: launchClient)
                delivery = .launch(room.id)
            }
            // Another reader can save even the same text while the receipt is in flight.
            if drafts.load(reference.id, base: base) == draft {
                drafts.remember(draft.selection, base: base)
                drafts.clear(reference.id, base: base)
            }
            draft.text = ""
            return delivery
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }
}
