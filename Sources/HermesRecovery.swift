import Foundation

struct HermesBeforeSendError: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

struct HermesRecovery {
    struct Pending: Codable, Equatable {
        enum Outcome: String, Codable { case sending, notSent, uncertain }
        var id = UUID().uuidString
        var text: String
        var images: [String]
        var outcome: Outcome = .sending
    }
    struct State: Codable, Equatable {
        var draft = ""
        var images: [String] = []
        var pending: Pending?

        mutating func restore() -> Bool {
            guard let pending, draft.isEmpty, images.isEmpty else { return false }
            draft = pending.text
            images = pending.images
            self.pending = nil
            return true
        }
    }
    let file: URL?

    init(base: String, roomID: String, directory: URL? = Self.defaultDirectory) {
        file = directory?.appendingPathComponent(TalkCache.digest(base + "\u{0}" + roomID) + ".json")
    }
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("hermes-recovery", isDirectory: true)
    }
    func load() throws -> State {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return State() }
        var state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        if state.pending?.outcome == .sending { state.pending?.outcome = .uncertain }
        return state
    }
    func finish(id: String, outcome: Pending.Outcome?) throws -> State {
        var state = try load()
        guard state.pending?.id == id else { return state }
        if let outcome { state.pending?.outcome = outcome }
        else { state.pending = nil }
        try save(state)
        return state
    }
    func saveDraft(_ draft: String, images: [String]) throws -> State {
        var state = try load()
        state.draft = draft
        state.images = images
        try save(state)
        return state
    }
    func save(_ state: State) throws {
        guard file != nil else { return }
        try saveEncoded(JSONEncoder().encode(state))
    }
    func saveEncoded(_ data: Data) throws {
        guard let file else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }
}
