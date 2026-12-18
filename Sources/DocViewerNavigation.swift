import Foundation
import Observation

@MainActor @Observable final class DocViewerNavigation {
    var route:FileRoute?
    @ObservationIgnored private var task:Task<Void,Never>?
    @ObservationIgnored private var generation = UUID()
    func open(_ path:String,base:String,heading:String? = nil) {
        select {
            let opener = FileOpener(base:base)
            await opener.open(path)
            return Self.destination(opener.route,heading:heading)
        }
    }
    static func destination(_ route:FileRoute?,heading:String?)->FileRoute? {
        guard let heading, case .reader(let url,_) = route, var target = DocViewerMetadata.target(url) else { return route }
        // The fragment belongs to this navigation, not the cached file identity.
        target.initialHeading = heading
        return .document(target)
    }
    @discardableResult func select(_ work:@escaping @MainActor () async -> FileRoute?) -> Task<Void,Never> {
        cancel()
        let current = generation
        let next = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await work()
            guard let self, current == generation, !Task.isCancelled else {
                if case .hand(let url,_) = result { await DocViewerTransfer.removeTemporaryShare(url) }
                return
            }
            route = result; task = nil
        }
        task = next
        return next
    }
    func cancel() { generation = UUID(); task?.cancel(); task = nil }
}
