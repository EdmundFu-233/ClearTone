import Foundation
import Combine

protocol LibrarySubscriptionProvider: Sendable {
    func fetchSubscribedAlbums(limit: Int) async throws -> [Album]
    func fetchSubscribedArtists(limit: Int) async throws -> [Artist]
    func fetchSubscribedRadios(limit: Int) async throws -> [RadioStation]
    func fetchUserCounts() async throws -> [String: Int]
    func subscribePlaylist(id: String, subscribe: Bool) async throws
    func subscribeAlbum(id: String, subscribe: Bool) async throws
    func subscribeArtist(id: String, subscribe: Bool) async throws
    func subscribeRadio(id: String, subscribe: Bool) async throws
}
extension NeteaseProvider: LibrarySubscriptionProvider {}

/// 「我的音乐」的资料库数据：收藏的专辑 / 歌手 / 电台 + 收藏数量汇总。
/// 放在 Core 是为了让换号、迟到响应与取消收藏的提交顺序都可以离线测试。
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var contextKey: String?
    @Published private(set) var albums: [Album] = []
    @Published private(set) var artists: [Artist] = []
    @Published private(set) var radios: [RadioStation] = []
    @Published private(set) var counts: [String: Int] = [:]

    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var failedSections: Set<Section> = []

    enum Section: String, CaseIterable, Identifiable, Hashable {
        case albums, artists, radios
        var id: String { rawValue }
        var title: String {
            switch self {
            case .albums: return "专辑"
            case .artists: return "歌手"
            case .radios: return "电台"
            }
        }
        var systemImage: String {
            switch self {
            case .albums: return "square.stack"
            case .artists: return "person.wave.2"
            case .radios: return "dot.radiowaves.left.and.right"
            }
        }
    }

    private let provider: any LibrarySubscriptionProvider
    private var loadToken = UUID()
    private var mutationGeneration = 0

    init(provider: any LibrarySubscriptionProvider = NeteaseProvider.shared) {
        self.provider = provider
    }

    func activateContext(_ key: String, isLoggedIn: Bool) {
        guard contextKey != key else { return }
        contextKey = key
        loadToken = UUID()
        mutationGeneration &+= 1
        albums = []
        artists = []
        radios = []
        counts = [:]
        isLoading = isLoggedIn
        errorMessage = nil
        failedSections = []
    }

    // MARK: - 加载

    func load(isLoggedIn: Bool) async {
        let context = contextKey
        let token = UUID()
        loadToken = token
        errorMessage = nil
        failedSections = []

        guard isLoggedIn else {
            albums = []; artists = []; radios = []; counts = [:]
            isLoading = false
            return
        }

        isLoading = albums.isEmpty && artists.isEmpty && radios.isEmpty
        async let a: Void = loadAlbums(context: context, token: token)
        async let b: Void = loadArtists(context: context, token: token)
        async let c: Void = loadRadios(context: context, token: token)
        async let d: Void = loadCounts(context: context, token: token)
        _ = await (a, b, c, d)

        guard contextKey == context, loadToken == token, !Task.isCancelled else { return }
        isLoading = false
    }

    private func loadAlbums(context: String?, token: UUID) async {
        do {
            let loaded = try await provider.fetchSubscribedAlbums(limit: 60)
            guard contextKey == context, loadToken == token, !Task.isCancelled else { return }
            albums = loaded
        } catch {
            guard contextKey == context, loadToken == token else { return }
            CTLog.general.error("加载收藏专辑失败: \(CTLog.sanitize(error.localizedDescription))")
            failedSections.insert(.albums)
        }
    }

    private func loadArtists(context: String?, token: UUID) async {
        do {
            let loaded = try await provider.fetchSubscribedArtists(limit: 60)
            guard contextKey == context, loadToken == token, !Task.isCancelled else { return }
            artists = loaded
        } catch {
            guard contextKey == context, loadToken == token else { return }
            CTLog.general.error("加载关注歌手失败: \(CTLog.sanitize(error.localizedDescription))")
            failedSections.insert(.artists)
        }
    }

    private func loadRadios(context: String?, token: UUID) async {
        do {
            let loaded = try await provider.fetchSubscribedRadios(limit: 60)
            guard contextKey == context, loadToken == token, !Task.isCancelled else { return }
            radios = loaded
        } catch {
            guard contextKey == context, loadToken == token else { return }
            CTLog.general.error("加载收藏电台失败: \(CTLog.sanitize(error.localizedDescription))")
            failedSections.insert(.radios)
        }
    }

    private func loadCounts(context: String?, token: UUID) async {
        do {
            let loaded = try await provider.fetchUserCounts()
            guard contextKey == context, loadToken == token, !Task.isCancelled else { return }
            counts = loaded
        } catch {
            guard contextKey == context, loadToken == token else { return }
            CTLog.general.error("加载收藏统计失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }

    // MARK: - 取消收藏

    @discardableResult
    func unsubscribe(_ target: SubscribeTarget, name: String) async -> Bool {
        let context = contextKey
        let mutation = mutationGeneration
        do {
            switch target {
            case .playlist(let id): try await provider.subscribePlaylist(id: id, subscribe: false)
            case .album(let id): try await provider.subscribeAlbum(id: id, subscribe: false)
            case .artist(let id): try await provider.subscribeArtist(id: id, subscribe: false)
            case .radio(let id): try await provider.subscribeRadio(id: id, subscribe: false)
            }
            // 账号切换后，旧账号的成功写请求只能结束在服务端，不能改新账号内存。
            guard contextKey == context, mutationGeneration == mutation else { return false }
            switch target {
            case .album: albums.removeAll { $0.id == target.id }
            case .artist: artists.removeAll { $0.id == target.id }
            case .radio: radios.removeAll { $0.id == target.id }
            case .playlist: break
            }
            if let key = target.countKey, let value = counts[key], value > 0 {
                counts[key] = value - 1
            }
            CTLog.general.info("已取消收藏\(target.displayName)：\(name)")
            return true
        } catch {
            guard contextKey == context, mutationGeneration == mutation else { return false }
            CTLog.general.error("取消收藏失败: \(CTLog.sanitize(error.localizedDescription))")
            errorMessage = "取消收藏失败：\(error.ctUserMessage)"
            return false
        }
    }
}
