import Foundation

@MainActor
final class AIHiddenShelf {
    private static let key = "aiHiddenShelfItems"
    private let defaults: UserDefaults
    private let isReadable: Bool
    private(set) var ids: Set<UUID>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.key)
        if stored == nil {
            self.isReadable = true
            self.ids = []
        } else if let strings = stored as? [String] {
            let parsed = strings.compactMap { UUID(uuidString: $0) }
            let readable = parsed.count == strings.count
            self.isReadable = readable
            self.ids = readable ? Set(parsed) : []
        } else {
            self.isReadable = false
            self.ids = []
        }
    }

    func hide(_ id: UUID) {
        guard isReadable else { return }
        guard ids.insert(id).inserted else { return }
        save()
    }

    func prune(keeping live: Set<UUID>) {
        guard isReadable else { return }
        let next = ids.intersection(live)
        guard next != ids else { return }
        ids = next
        save()
    }

    static func mayPrune(shelfLoadProblem: ShelfModel.LoadProblem?, recoveryHeld: Bool?) -> Bool {
        shelfLoadProblem == nil && recoveryHeld == false
    }

    func visibleNames(_ items: [ShelfItem]) -> [String] {
        guard isReadable else { return [] }
        return Self.visibleNames(items, hiddenIDs: ids)
    }

    static func visibleNames(_ items: [ShelfItem], hiddenIDs: Set<UUID>) -> [String] {
        items.filter { !hiddenIDs.contains($0.id) }.map { $0.url.lastPathComponent }
    }

    private func save() { defaults.set(ids.map(\.uuidString).sorted(), forKey: Self.key) }
}
