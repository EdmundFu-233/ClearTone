import Combine
import Foundation

/// Each recommendation feed owns its request and retains successful results on refresh failure.
@MainActor
final class RecommendationSection<Item>: ObservableObject {
    struct Snapshot {
        var items: [Item] = []
        var isLoading = false
        var error: MusicError?
    }

    @Published private var snapshot = Snapshot()
    private var context: String?
    private var request = UUID()

    func snapshot(for context: String) -> Snapshot {
        self.context == context ? snapshot : Snapshot(isLoading: true)
    }

    func reset(for context: String) {
        request = UUID()
        self.context = context
        snapshot = Snapshot()
    }

    func load(for context: String, fetch: () async throws -> [Item]) async {
        if self.context != context { reset(for: context) }
        guard !snapshot.isLoading else { return }
        let token = UUID()
        request = token
        snapshot.isLoading = true
        snapshot.error = nil
        defer { if request == token { snapshot.isLoading = false } }
        do {
            let items = try await fetch()
            guard request == token, !Task.isCancelled else { return }
            snapshot.items = items
        } catch {
            guard request == token, !Task.isCancelled else { return }
            let error = MusicError.from(error)
            if error != .cancelled { snapshot.error = error }
        }
    }

    func updateItems(for context: String, _ update: (inout [Item]) -> Void) {
        guard self.context == context else { return }
        update(&snapshot.items)
    }
}
