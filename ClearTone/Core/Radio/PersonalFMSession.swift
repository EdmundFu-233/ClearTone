import Foundation
import Combine

/// 私人 FM 的状态机：取歌、换一批、播到最后一首时自动续拉。
///
/// 接口每次只给 3 首，「私人 FM 是无尽的」全靠客户端续。续拉必须独立于页面 ——
/// 用户点了播放就会切去别的页，所以它是共享实例，而不是视图里的 `@State`。
@MainActor
final class PersonalFMSession: ObservableObject {
    static let shared = PersonalFMSession(
        player: PlayerController.shared, retryDelay: .seconds(5), fetch: fetchFromNetease
    )

    private static func fetchFromNetease() async throws -> [Song] {
        try await NeteaseProvider.shared.fetchPersonalFM()
    }

    @Published private(set) var songs: [Song] = []
    @Published private(set) var isLoading = false
    /// 整页错误：一首都没有时才显示
    @Published private(set) var errorMessage: String?
    /// 续拉失败：列表保留，只在底部提示
    @Published private(set) var appendError: String?

    private let player: PlayerController
    private let fetch: @MainActor () async throws -> [Song]
    private let retryDelay: Duration
    private var loadToken = UUID()
    private var contextKey: String?
    /// 由 FM 放进播放队列的条目。队列里一个都不剩，说明用户已经改播别的了。
    private var queuedItemIDs: Set<UUID> = []
    private var queueObserver: AnyCancellable?
    private var refillTask: Task<Void, Never>?

    init(
        player: PlayerController,
        retryDelay: Duration,
        fetch: @escaping @MainActor () async throws -> [Song]
    ) {
        self.player = player
        self.retryDelay = retryDelay
        self.fetch = fetch
    }

    /// 页面出现或换号时调用。同一账号下已有内容就不重拉，避免切页回来换掉正在听的一批。
    func open(contextKey: String) async {
        guard self.contextKey != contextKey || songs.isEmpty else { return }
        if self.contextKey != contextKey {
            stopRefilling()
            songs = []
        }
        self.contextKey = contextKey
        await reload()
    }

    /// 换一批
    func reload() async {
        let token = UUID()
        loadToken = token
        isLoading = true
        errorMessage = nil
        appendError = nil
        do {
            let batch = try await fetch()
            guard loadToken == token else { return }
            // 换了一批之后，正在播的旧队列不该再被续上新内容
            stopRefilling()
            songs = Self.unique(batch, excluding: [])
        } catch {
            guard loadToken == token else { return }
            if songs.isEmpty { errorMessage = error.ctUserMessage } else { appendError = error.ctUserMessage }
        }
        isLoading = false
    }

    /// 再来一批，接在列表后面；FM 正在播放时同时接进播放队列。
    @discardableResult
    func loadMore() async -> Bool {
        guard !isLoading else { return false }
        let token = UUID()
        loadToken = token
        isLoading = true
        appendError = nil
        defer { if loadToken == token { isLoading = false } }
        do {
            let batch = try await fetch()
            guard loadToken == token else { return false }
            // 同一首可能在不同批次里重复出现
            let fresh = Self.unique(batch, excluding: Set(songs.map(\.id)))
            songs.append(contentsOf: fresh)
            appendToQueue(fresh)
            return !fresh.isEmpty
        } catch {
            guard loadToken == token else { return false }
            appendError = error.ctUserMessage
            CTLog.general.error("加载私人 FM 失败: \(CTLog.sanitize(error.localizedDescription))")
            return false
        }
    }

    func play(startAt index: Int) {
        guard songs.indices.contains(index) else { return }
        stopRefilling()
        player.play(songs: songs, startAt: index)
        queuedItemIDs = Set(player.queue.items.map(\.id))
        queueObserver = player.$queue.sink { [weak self] queue in self?.queueChanged(queue) }
    }

    private func queueChanged(_ queue: PlayQueue) {
        guard queue.items.contains(where: { queuedItemIDs.contains($0.id) }) else {
            stopRefilling()
            return
        }
        guard queue.currentIndex >= queue.items.count - 1, refillTask == nil else { return }
        refillTask = Task { [weak self, retryDelay] in
            for attempt in 1...3 {
                guard let self, !Task.isCancelled else { return }
                if await self.loadMore() { break }
                if attempt < 3 { try? await Task.sleep(for: retryDelay) }
            }
            guard !Task.isCancelled else { return }
            self?.refillTask = nil
        }
    }

    private func appendToQueue(_ fresh: [Song]) {
        guard !queuedItemIDs.isEmpty, !fresh.isEmpty else { return }
        // 最后一首已经播完才等到新歌：接着往下放
        let ended = player.playbackState == .idle && player.currentSong != nil
        let previousCount = player.queue.items.count
        player.appendToQueue(fresh)
        queuedItemIDs.formUnion(player.queue.items.dropFirst(previousCount).map(\.id))
        if ended { player.next() }
    }

    private func stopRefilling() {
        queueObserver = nil
        queuedItemIDs = []
        refillTask?.cancel()
        refillTask = nil
    }

    private static func unique(_ batch: [Song], excluding existing: Set<String>) -> [Song] {
        var seen = existing
        return batch.filter { seen.insert($0.id).inserted }
    }
}
