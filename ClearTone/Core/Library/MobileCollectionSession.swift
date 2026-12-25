import Foundation
import Combine

/// 手机端详情/分页逻辑留在 Core，保持可离线测试。
@MainActor
final class MobileCollectionSession: ObservableObject {
    enum Kind: Hashable { case playlist(String), album(String), artist(String) }
    @Published private(set) var title = "加载中"
    @Published private(set) var descriptionText: String?
    @Published private(set) var coverURL: URL?
    @Published private(set) var songs: [Song] = []
    @Published private(set) var albums: [Album] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var hasMore = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isPreparingPlayAll = false
    @Published private(set) var playAllError: String?
    private let provider: any MusicProvider
    private var generation = 0
    private var kind: Kind?
    private var contextKey = ""
    private var page = 1
    private let pageSize = 100
    private var total = 0
    private var orderedTrackIDs: [String]?
    private var hasLoaded = false

    init(provider: any MusicProvider = NeteaseProvider.shared) { self.provider = provider }

    /// 初次加载；同歌单/同账号的 `forceRefresh` 失败时保留已加载内容。
    func load(
        _ kind: Kind, forceRefresh: Bool = false, contextKey: String = ""
    ) async {
        // 从子页返回时 `.task` 会重跑：内容还在就别清空，否则会丢掉已翻的页和滚动位置。
        if !forceRefresh, hasLoaded, self.kind == kind, self.contextKey == contextKey { return }
        let sameTarget = self.kind == kind && self.contextKey == contextKey && forceRefresh
        generation += 1
        let token = generation
        self.kind = kind
        self.contextKey = contextKey
        errorMessage = nil
        playAllError = nil
        isLoadingMore = false
        // 换代之后，旧的「播放全部」等待不会再走到自己的 defer，这里必须替它复位。
        isPreparingPlayAll = false

        if !sameTarget {
            hasLoaded = false
            orderedTrackIDs = nil
            title = "加载中"; descriptionText = nil; coverURL = nil
            songs = []; albums = []
            page = 1; total = 0; hasMore = false
        }
        isLoading = songs.isEmpty
        defer { if token == generation { isLoading = false } }

        do {
            switch kind {
            case .playlist(let id):
                let detail = try await provider.fetchPlaylistDetail(id: id, forceRefresh: forceRefresh)
                guard token == generation, !Task.isCancelled else { return }
                let first = try await provider.fetchPlaylistTracks(
                    id: id, page: 1, limit: pageSize, forceRefresh: forceRefresh,
                    orderedTrackIDs: detail.orderedTrackIDs
                )
                guard token == generation, !Task.isCancelled else { return }
                title = detail.playlist.name
                descriptionText = detail.playlist.descriptionText
                coverURL = detail.playlist.coverURL
                orderedTrackIDs = detail.orderedTrackIDs
                total = detail.totalTrackCount > 0 ? detail.totalTrackCount : (detail.orderedTrackIDs?.count ?? 0)
                // detail 中的 seed 与第 1 页重叠，必须替换而非追加。
                songs = unique(first)
                page = 1
                hasMore = morePages(pageCount: first.count, total: total, page: 1)
            case .album(let id):
                let detail = try await provider.fetchAlbumDetail(id: id, forceRefresh: forceRefresh)
                guard token == generation, !Task.isCancelled else { return }
                title = detail.playlist.name; descriptionText = detail.playlist.descriptionText
                coverURL = detail.playlist.coverURL; songs = unique(detail.tracks)
                albums = []; hasMore = false
            case .artist(let id):
                let detail = try await provider.fetchArtistDetail(id: id, forceRefresh: forceRefresh)
                guard token == generation, !Task.isCancelled else { return }
                title = detail.artist.name; coverURL = detail.artist.avatarURL
                songs = unique(detail.hotSongs); albums = detail.albums
                hasMore = false
            }
            hasLoaded = true
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            // 刷新失败保留旧页面；初次加载或切换账号/歌单时仍是空内容 + 错误。
            errorMessage = error.ctUserMessage
            CTLog.general.error("详情页加载失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }

    func loadMore() async {
        guard case .playlist(let id) = kind, hasMore, !isLoading, !isLoadingMore else { return }
        let token = generation
        let nextPage = page + 1
        isLoadingMore = true; errorMessage = nil
        defer { if token == generation { isLoadingMore = false } }
        do {
            let next = try await provider.fetchPlaylistTracks(
                id: id, page: nextPage, limit: pageSize, forceRefresh: false,
                orderedTrackIDs: orderedTrackIDs
            )
            guard token == generation, !Task.isCancelled else { return }
            songs = unique(songs + next)
            page = nextPage
            hasMore = morePages(pageCount: next.count, total: total, page: nextPage)
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            errorMessage = error.ctUserMessage
        }
    }

    /// 等待完整分页后返回可播放队列。失败时保留已经加载的页与当前页码，
    /// 再次调用会从同一失败页重试；切歌单/账号/手动换队列由调用方再校验。
    func preparePlayAll() async -> [Song]? {
        let token = generation
        isPreparingPlayAll = true
        playAllError = nil
        defer { if token == generation { isPreparingPlayAll = false } }
        while hasMore {
            // 用户刚点过「加载更多」：等那一页回来再接着翻，不能当成失败。
            if isLoadingMore {
                try? await Task.sleep(for: .milliseconds(50))
                guard token == generation, !Task.isCancelled else { return nil }
                continue
            }
            let previousPage = page
            await loadMore()
            guard token == generation, !Task.isCancelled else { return nil }
            if let errorMessage {
                playAllError = errorMessage
                return nil
            }
            if page == previousPage, hasMore, !isLoadingMore {
                playAllError = "分页没有取得新曲目，请重试"
                return nil
            }
        }
        return songs
    }

    private func morePages(pageCount: Int, total: Int, page: Int) -> Bool {
        // 知道总数就按总数翻：下架歌曲会让某一页不足 pageSize，那不代表到底了。
        guard total > 0 else { return pageCount >= pageSize }
        return page * pageSize < total
    }

    private func unique(_ songs: [Song]) -> [Song] {
        var seen = Set<String>()
        return songs.filter { seen.insert($0.id).inserted }
    }

    func cancel() {
        generation += 1
        isLoading = false
        isLoadingMore = false
        isPreparingPlayAll = false
        errorMessage = nil
        playAllError = nil
    }
}
