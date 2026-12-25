import Foundation
import CryptoKit

/// 缓存意图必须显式表达，不能把所有 `cacheTTL == nil` 都当成实时读取。
enum NetworkCacheIntent: Sendable {
    case normal
    /// 用户主动下拉/重试：绕过 Swift 与 Node 两层缓存。
    case userRefresh
    /// 私人 FM 换批、私信、会话旁证等结果随时间变化且不能复用。
    case realtime

    var bypassesBackend: Bool { self != .normal }
}

/// macOS 通过本地辅助进程、iOS 通过原生加密传输访问网易云 API
public actor NeteaseProvider: MusicProvider {
    public let identifier = "netease"
    public let displayName = "网易云音乐"

    /// 全局共享实例：让内存缓存跨视图复用（各页面原本各建一个实例，缓存互不相通）
    public static let shared = NeteaseProvider()

    private let session: URLSession
    /// 本地辅助进程专用：拒绝一切重定向，避免 X-CT-Cookie / X-CT-Token 被转走。
    private let helperSession: URLSession
    private let decoder: JSONDecoder

    // MARK: - 响应缓存

    private struct CacheEntry {
        let data: Data
        let expiresAt: Date
    }

    /// 只读接口的短时缓存，避免页面来回切换重复请求；写操作后按前缀失效
    private var responseCache: [String: CacheEntry] = [:]
    private var responseCacheBytes = 0
    /// 清缓存后，旧的在途响应不能重新填回。失效操作也必须推进代次。
    private(set) var responseCacheGeneration = 0

    /// 缓存硬上限。原先的 256 只是「触发 prune 的阈值」而非上限 ——
    /// pruneExpiredCache 只删过期项，写入速率高于过期速率时字典单调增长
    /// （一个 1000 首歌单 10 页约 1.5MB），最坏可达数百 MB 后被 jetsam 杀掉。
    private static let responseCacheEntryLimit = 128
    private static let responseCacheByteLimit = 32 * 1024 * 1024

    struct PlaybackTransport: Sendable {
        let cookie: @Sendable () -> String
        let request: @Sendable (String, [String: String], String?) async throws -> Data
        let probe: @Sendable (URLRequest) async throws -> Int?
    }

    struct SessionProbeTransport: Sendable {
        let request: @Sendable (String?) async throws -> Data
    }

    private let playbackTransport: PlaybackTransport?
    private let sessionProbeTransport: SessionProbeTransport?

    public init() { self.init(playbackTransport: nil) }

    init(playbackTransport: PlaybackTransport?, sessionProbeTransport: SessionProbeTransport? = nil) {
        self.playbackTransport = playbackTransport
        self.sessionProbeTransport = sessionProbeTransport
        self.session = URLSession(configuration: Self.makeSessionConfiguration())
        self.helperSession = URLSession(
            configuration: Self.makeSessionConfiguration(),
            delegate: RedirectGuard(),
            delegateQueue: nil
        )
        self.decoder = JSONDecoder()
    }

    private static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = true
        // 不做 cookie 持久化：网易云凭据一律走 X-CT-Cookie 头传给辅助进程。
        // 若保留默认 cookie 存储，URLSession 会在 ~/Library/HTTPStorages/com.cleartone.app
        // 建容器目录，而该目录会被 LaunchServices 误注册成 com.cleartone.app 这个 bundle，
        // 顶掉真正的 App 注册，导致 Finder/Dock 显示通用图标。
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }

    #if os(macOS)
    @MainActor
    private var helper: HelperProcessManager { HelperProcessManager.shared }
    #endif

    /// 收藏失败时给用户看的话。
    ///
    /// 服务端对 405 / 524 的原文（「操作过于频繁」「当前环境异常」）
    /// 都没说「别再点」—— 而这两个码是**限流**，用户看不懂就会继续点，
    /// 每一次重试都把限流窗口延长一点（实测 405/524 是账号级的，
    /// 连 `/playlist/subscribe` 都一起挂）。所以这里补一句可执行的建议。
    nonisolated static func likeFailureMessage(_ json: [String: Any]) -> String {
        let code = json["code"] as? Int ?? -1
        let serverText = (json["message"] ?? json["msg"]) as? String
        switch code {
        case 405, 524:
            let reason = serverText ?? "被网易云限流"
            return "\(reason)。这是账号级限流，连点只会让等待更久，请 \(Int(AppState.likeWriteCooldownSeconds)) 秒后再试一次"
        default:
            return serverText ?? "操作失败"
        }
    }

    // MARK: - 凭据读取

    /// 读网易云凭据，并顺带**归一化**。
    ///
    /// 归一化放在读路径而不是只在写入路径，是为了顺带修好**已经存脏的**
    /// 凭据：旧版本原样存了 `login_qr_check.js` 返回的 Set-Cookie 拼接串，
    /// 用户不必重新扫码就能受益。`normalize` 是幂等的，正常凭据不受影响。
    ///
    /// 全部 cookie 读取都必须走这里 —— 漏一处就等于往上游发一个
    /// 带 134 段（含 `Expires=...GMT` 这种未编码值）的畸形 Cookie 头。
    nonisolated static func loadLoginCookie() throws -> String? {
        // ⚠️ 这里必须直接读 KeychainStore，不能写成 `try Self.loadLoginCookie()`。
        // 批量替换读取点时曾把**这一行自己**也替换掉，于是变成无限递归，
        // 启动即栈溢出（`EXC_BAD_ACCESS` / SIGSEGV，崩溃栈全在
        // loadLoginCookie 里）。所以下面这一行不是冗余，它是唯一的出口。
        guard let raw = try KeychainStore.shared.load(for: .neteaseCookie) else { return nil }
        let normalized = NeteaseCookieNormalizer.normalize(raw)
        return normalized.isEmpty ? nil : normalized
    }

    // MARK: - 认证

    public func fetchQRCodeKey() async throws -> String {
        // randomCNIP：辅助进程从本机回环访问时，用随机中国 IP 填充 X-Real-IP，
        // 避免网易云风控将登录环境判定为异常（手机扫码报“设备环境异常”）
        let data = try await request("/login/qr/key", query: ["randomCNIP": "true"])
        let json = try parseJSON(data)
        guard let unikey = json["data"] as? [String: Any],
              let key = unikey["unikey"] as? String else {
            throw MusicError.invalidResponse
        }
        return key
    }

    public func fetchQRCodeImage(key: String) async throws -> URL {
        #if os(iOS)
        // QR 图像在设备上生成，避免把登录 key 发送给第三方图片服务。
        return try NeteaseMobileRoute.qrURL(key: key)
        #else
        // qrimg 接口返回 base64 图片，但 api-enhanced 的 /login/qr/create 直接返回 qrimg URL
        let data = try await request("/login/qr/create", query: ["key": key, "qrimg": "true"])
        let json = try parseJSON(data)
        guard let dataDict = json["data"] as? [String: Any],
              let qrimg = dataDict["qrimg"] as? String,
              let url = URL(string: qrimg) else {
            throw MusicError.invalidResponse
        }
        return url
        #endif
    }

    public func checkQRCodeStatus(key: String) async throws -> QRLoginStatus {
        // timestamp 保证每次轮询的 URL 不同，避免辅助进程 apicache 缓存旧的扫码状态（2 分钟）
        let timestamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let data = try await request("/login/qr/check", query: ["key": key, "timestamp": timestamp, "randomCNIP": "true"])
        let json = try parseJSON(data)
        guard let code = json["code"] as? Int else { throw MusicError.invalidResponse }

        switch code {
        case 800: return .expired
        case 801: return .waitingScan
        case 802: return .scannedWaitingConfirm
        case 803:
            guard let cookie = json["cookie"] as? String else { throw MusicError.invalidResponse }
            return .success(cookie: cookie)
        default:
            return .failed(json["message"] as? String ?? "未知错误")
        }
    }

    public func logout() async throws {
        // 无论服务端登出是否成功，都必须清除本地凭据，否则下次启动会自动重新登录
        defer {
            try? KeychainStore.shared.delete(for: .neteaseCookie)
            try? KeychainStore.shared.delete(for: .neteaseUserID)
            sessionGuard.reset()
            clearCache()
        }
        let cookie = try? Self.loadLoginCookie()
        _ = try await request("/logout", cookie: cookie, method: "POST")
    }

    /// 登录态换了人（扫码成功）时复位会话闸门，
    /// 否则新会话要背上旧会话攒下的疑似次数，第一次 301 就去打探针。
    public func resetSessionGuard() {
        sessionGuard.reset()
    }

    var sessionGuardState: SessionExpiryGuard { sessionGuard }

    public func fetchAccountInfo() async throws -> AccountInfo? {
        guard let cookie = try Self.loadLoginCookie() else { return nil }
        return try await fetchAccountInfo(cookie: cookie)
    }

    /// 先验证临时登录凭据，再让调用方提交到钥匙串。
    func fetchAccountInfo(cookie: String) async throws -> AccountInfo? {
        let data = try await request("/user/account", cookie: cookie)
        let json = try parseJSON(data)
        guard let account = json["account"] as? [String: Any],
              let profile = json["profile"] as? [String: Any] else {
            // 返回 nil 会让调用方当成「已退出」并清掉收藏缓存，所以必须有明确证据：
            // account 为 null，或是没有资料的游客账号。风控响应缺字段只算这次没查到。
            let account = json["account"] as? [String: Any]
            let isGuest = (account?["anonimousUser"] as? Bool) == true
            if isGuest || Self.classifyProbeResponse(data) == .unauthenticated { return nil }
            throw MusicError.invalidResponse
        }

        let userID = String(describing: account["id"] ?? "")
        let nickname = profile["nickname"] as? String ?? "未知用户"
        let avatarURL = (profile["avatarUrl"] as? String).flatMap(URL.init)
        let vipType = account["vipType"] as? Int ?? 0
        return AccountInfo(userID: userID, nickname: nickname, avatarURL: avatarURL, isVIP: vipType > 0)
    }

    // MARK: - 搜索

    public func search(query: String, type: SearchType, page: Int, limit: Int) async throws -> SearchResult {
        let typeCode: Int
        switch type {
        case .song: typeCode = 1
        case .artist: typeCode = 100
        case .album: typeCode = 10
        case .playlist: typeCode = 1000
        }

        let data = try await request("/cloudsearch", query: [
            "keywords": query,
            "type": String(typeCode),
            "limit": String(limit),
            "offset": String((page - 1) * limit),
        ], cacheTTL: 120)
        let json = try parseJSON(data)
        guard let result = json["result"] as? [String: Any] else { throw MusicError.invalidResponse }

        var searchResult = SearchResult()

        switch type {
        case .song:
            if let songs = result["songs"] as? [[String: Any]] {
                searchResult.songs = songs.compactMap { Self.mapSong($0) }
            }
            searchResult.totalCount = result["songCount"] as? Int ?? 0
        case .artist:
            if let artists = result["artists"] as? [[String: Any]] {
                searchResult.artists = artists.map { Self.mapArtist($0) }
            }
            searchResult.totalCount = result["artistCount"] as? Int ?? 0
        case .album:
            if let albums = result["albums"] as? [[String: Any]] {
                searchResult.albums = albums.map { Self.mapAlbum($0) }
            }
            searchResult.totalCount = result["albumCount"] as? Int ?? 0
        case .playlist:
            if let playlists = result["playlists"] as? [[String: Any]] {
                searchResult.playlists = playlists.map { Self.mapPlaylist($0) }
            }
            searchResult.totalCount = result["playlistCount"] as? Int ?? 0
        }

        searchResult.hasMore = searchResult.canLoadNextPage(
            reported: result["hasMore"] as? Bool, page: page, limit: limit
        )
        return searchResult
    }

    // MARK: - 歌单/专辑

    public func fetchPlaylistDetail(id: String) async throws -> PlaylistDetail {
        try await fetchPlaylistDetail(id: id, forceRefresh: false)
    }

    /// - Parameter forceRefresh: 绕过响应缓存（缓存校准用）。为 `false` 时
    ///   300 秒内的相同请求由内存响应缓存直接返回。
    public func fetchPlaylistDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail {
        let cookie = try Self.loadLoginCookie() ?? ""
        let data = try await request(
            "/playlist/detail", query: ["id": id], cookie: cookie,
            cacheTTL: forceRefresh ? nil : 300,
            cacheIntent: forceRefresh ? .userRefresh : .normal
        )
        let json = try parseJSON(data)
        guard let playlistDict = json["playlist"] as? [String: Any] else { throw MusicError.invalidResponse }

        let playlist = Self.mapPlaylist(playlistDict)
        let rawTrackIDs = (playlistDict["trackIds"] as? [[String: Any]])?.compactMap { $0["id"] }
        let orderedTrackIDs = rawTrackIDs?.map { String(describing: $0) }
        let trackIds = rawTrackIDs ?? []
        let hasManifest = playlistDict.keys.contains("trackCount") || playlistDict.keys.contains("trackIds")
        let totalCount = playlistDict["trackCount"] as? Int ?? trackIds.count

        // 只取前 50 首用于展示，完整分页用 fetchPlaylistTracks
        let tracks = (playlistDict["tracks"] as? [[String: Any]])?.compactMap { Self.mapSong($0) } ?? []

        return PlaylistDetail(
            playlist: playlist, tracks: tracks, totalTrackCount: totalCount,
            hasTrackManifest: hasManifest, orderedTrackIDs: orderedTrackIDs
        )
    }

    public func fetchPlaylistTracks(id: String, page: Int, limit: Int) async throws -> [Song] {
        try await fetchPlaylistTracks(id: id, page: page, limit: limit, forceRefresh: false)
    }

    /// - Parameter forceRefresh: 绕过响应缓存（缓存校准用）。
    public func fetchPlaylistTracks(id: String, page: Int, limit: Int, forceRefresh: Bool) async throws -> [Song] {
        try await fetchPlaylistTracks(
            id: id, page: page, limit: limit, forceRefresh: forceRefresh,
            orderedTrackIDs: nil
        )
    }

    public func fetchPlaylistTracks(
        id: String, page: Int, limit: Int, forceRefresh: Bool,
        orderedTrackIDs: [String]?
    ) async throws -> [Song] {
        let cookie = try Self.loadLoginCookie() ?? ""
        let offset = max(0, (page - 1) * limit)
        if let orderedTrackIDs {
            guard offset < orderedTrackIDs.count else { return [] }
            let ids = Array(orderedTrackIDs.dropFirst(offset).prefix(limit))
            guard !ids.isEmpty else { return [] }
            let data = try await request(
                "/song/detail", query: ["ids": ids.joined(separator: ",")],
                cookie: cookie, cacheTTL: forceRefresh ? nil : 300,
                cacheIntent: forceRefresh ? .userRefresh : .normal
            )
            let json = try parseJSON(data)
            guard let songs = json["songs"] as? [[String: Any]] else { throw MusicError.invalidResponse }
            // 上游偶尔会回重复条目，uniqueKeysWithValues 遇到重复键会直接崩溃
            let byID = Dictionary(songs.compactMap { song -> (String, Song)? in
                guard let mapped = Self.mapSong(song) else { return nil }
                return (mapped.id, mapped)
            }, uniquingKeysWith: { first, _ in first })
            return ids.compactMap { byID[$0] }
        }
        let data = try await request("/playlist/track/all", query: [
            "id": id,
            "limit": String(limit),
            "offset": String(offset),
        ], cookie: cookie, cacheTTL: forceRefresh ? nil : 300,
           cacheIntent: forceRefresh ? .userRefresh : .normal)
        let json = try parseJSON(data)
        guard let songs = json["songs"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return songs.compactMap { Self.mapSong($0) }
    }

    /// 已完整拉取过的歌单曲目：命中则瞬时显示，二次进入歌单不阻塞。
    ///
    /// 新鲜度分三档（判定见 `PlaylistTrackCachePolicy`）：可信窗口内直接用；
    /// 超过可信窗口但未过期时先渲染、再由调用方后台校准；过期则视为未命中。
    private var playlistTrackCache: [String: (songs: [Song], cachedAt: Date)] = [:]

    /// 歌单整表缓存的条数上限（每个 1000 首歌单约上千个 Song 对象）
    private static let playlistTrackCacheLimit = 8

    /// 歌单曲目缓存命中结果。
    public struct PlaylistTrackCacheHit: Sendable {
        public let songs: [Song]
        /// `false` 表示已过可信窗口：可以先渲染，但应后台重拉校准。
        public let isFresh: Bool
    }

    /// 查询歌单曲目缓存。返回 `nil` 表示没有可用缓存（未命中或已过期）。
    public func cachedPlaylistTracks(id: String) -> PlaylistTrackCacheHit? {
        guard let entry = playlistTrackCache[id] else { return nil }
        switch PlaylistTrackCachePolicy.decision(cachedAt: entry.cachedAt) {
        case .miss:
            playlistTrackCache[id] = nil
            return nil
        case .fresh:
            return PlaylistTrackCacheHit(songs: entry.songs, isFresh: true)
        case .stale:
            return PlaylistTrackCacheHit(songs: entry.songs, isFresh: false)
        }
    }

    /// 写入歌单曲目缓存。仅供 `streamPlaylistTracks` 与视图侧的缓存校准使用：
    /// 写入即刷新 `cachedAt`，让「刚校准过的清单」重新进入可信窗口。
    func storePlaylistTracks(_ songs: [Song], for id: String, expectedGeneration: Int? = nil) {
        if let expectedGeneration, expectedGeneration != responseCacheGeneration { return }
        playlistTrackCache[id] = (songs, Date())
        // 硬上限：原实现只在 >16 后按 TTL 过滤，若都未过期则无限增长
        guard playlistTrackCache.count > Self.playlistTrackCacheLimit else { return }
        let ordered = playlistTrackCache.sorted { $0.value.cachedAt < $1.value.cachedAt }
        let overflow = playlistTrackCache.count - Self.playlistTrackCacheLimit
        for (key, _) in ordered.prefix(overflow) {
            playlistTrackCache.removeValue(forKey: key)
        }
    }

    /// 歌单曲目分页并发拉取：最多 maxConcurrent 个请求同时进行，按页序 yield，调用方可边收边渲染。
    /// 原实现串行分页（单页约 2s，1000 首歌单需 20s+），并发后同一数据约 1/4 等待时间。
    /// - Parameter forceRefresh: 绕过响应缓存（缓存校准用）。
    public func streamPlaylistTracks(
        id: String,
        totalCount: Int,
        pageSize: Int = 100,
        maxConcurrent: Int = 4,
        forceRefresh: Bool = false
    ) -> AsyncThrowingStream<[Song], Error> {
        let pageCount = max(1, Int(ceil(Double(totalCount) / Double(pageSize))))
        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                // 清缓存/换号后，本次尚未结束的分页不能再把旧整表写回。
                let cacheGeneration = await self.responseCacheGeneration
                var assembled: [Song] = []
                var bufferedPages: [Int: [Song]] = [:]
                do {
                    try await withThrowingTaskGroup(of: (Int, [Song]).self) { group in
                        var nextToStart = 1
                        while nextToStart <= pageCount && nextToStart <= maxConcurrent {
                            let page = nextToStart
                            group.addTask {
                                (page, try await self.fetchPlaylistTracks(
                                    id: id, page: page, limit: pageSize, forceRefresh: forceRefresh
                                ))
                            }
                            nextToStart += 1
                        }
                        var nextToYield = 1
                        while let (page, songs) = try await group.next() {
                            // 后到的页先存着，等前面的页到齐再按顺序输出，保证列表顺序正确
                            if page == nextToYield {
                                assembled.append(contentsOf: songs)
                                continuation.yield(songs)
                                nextToYield += 1
                                while let buffered = bufferedPages.removeValue(forKey: nextToYield) {
                                    assembled.append(contentsOf: buffered)
                                    continuation.yield(buffered)
                                    nextToYield += 1
                                }
                            } else {
                                bufferedPages[page] = songs
                            }
                            if nextToStart <= pageCount {
                                let page = nextToStart
                                group.addTask {
                                    (page, try await self.fetchPlaylistTracks(
                                        id: id, page: page, limit: pageSize, forceRefresh: forceRefresh
                                    ))
                                }
                                nextToStart += 1
                            }
                        }
                    }
                    await self.storePlaylistTracks(
                        assembled, for: id, expectedGeneration: cacheGeneration
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func fetchAlbumDetail(id: String) async throws -> PlaylistDetail {
        try await fetchAlbumDetail(id: id, forceRefresh: false)
    }

    /// - Parameter forceRefresh: 绕过响应缓存（下拉刷新用）。
    public func fetchAlbumDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail {
        let data = try await request(
            "/album", query: ["id": id], cacheTTL: forceRefresh ? nil : 600,
            cacheIntent: forceRefresh ? .userRefresh : .normal
        )
        let json = try parseJSON(data)
        guard let albumDict = json["album"] as? [String: Any] else { throw MusicError.invalidResponse }
        let album = Self.mapAlbum(albumDict)
        let songs = (json["songs"] as? [[String: Any]])?.compactMap { Self.mapSong($0) } ?? []
        // 专辑的 `artist` 是完整的歌手对象（id + name + picUrl），不是字符串。
        // 只取 name 的话专辑页的歌手名就点不动 —— 那个按钮曾经是个空壳。
        let albumArtist = albumDict["artist"] as? [String: Any]
        let artistID = albumArtist.flatMap { dict -> String? in
            guard let raw = dict["id"] else { return nil }
            let value = String(describing: raw)
            return value == "0" ? nil : value
        }

        let playlist = Playlist(
            id: album.id, name: album.name, coverURL: album.coverURL,
            trackCount: songs.count, creatorName: albumArtist?["name"] as? String,
            source: .netease
        )
        return PlaylistDetail(playlist: playlist, tracks: songs,
                              totalTrackCount: songs.count, artistID: artistID)
    }

    public func fetchArtistDetail(id: String) async throws -> ArtistDetail {
        try await fetchArtistDetail(id: id, forceRefresh: false)
    }

    /// - Parameter forceRefresh: 绕过响应缓存（下拉刷新用）。
    public func fetchArtistDetail(id: String, forceRefresh: Bool) async throws -> ArtistDetail {
        let ttl: TimeInterval? = forceRefresh ? nil : 600
        let intent: NetworkCacheIntent = forceRefresh ? .userRefresh : .normal
        // 三个接口并发：串行要等 3 个 RTT，而它们互不依赖
        async let profileData = request("/artist/detail", query: ["id": id], cacheTTL: ttl, cacheIntent: intent)
        async let songsData = request("/artist/top/song", query: ["id": id], cacheTTL: ttl, cacheIntent: intent)
        async let albumsData = request("/artist/album", query: ["id": id, "limit": "20"], cacheTTL: ttl, cacheIntent: intent)

        let json = try parseJSON(await profileData)
        guard let artistDict = json["data"] as? [String: Any],
              let artistInfo = artistDict["artist"] as? [String: Any] else { throw MusicError.invalidResponse }
        let artist = Self.mapArtist(artistInfo)

        let songsJSON = try parseJSON(await songsData)
        let hotSongs = (songsJSON["songs"] as? [[String: Any]])?.compactMap { Self.mapSong($0) } ?? []

        let albumsJSON = try parseJSON(await albumsData)
        let albums = (albumsJSON["hotAlbums"] as? [[String: Any]])?.map { Self.mapAlbum($0) } ?? []

        return ArtistDetail(artist: artist, hotSongs: hotSongs, albums: albums)
    }

    // MARK: - 播放地址

    public func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel) async throws -> PlayableURL {
        try await fetchPlayableURL(songID: songID, quality: quality, forceRefresh: false)
    }

    public func fetchPlayableURL(
        songID: String, quality: AudioQuality.QualityLevel, forceRefresh: Bool
    ) async throws -> PlayableURL {
        try Task.checkCancellation()
        let cookie = try playbackCookie()
        let level: String
        switch quality {
        case .standard, .unknown: level = "standard"
        case .higher: level = "higher"
        case .exhigh: level = "exhigh"
        case .lossless: level = "lossless"
        case .hires: level = "hires"
        }
        let query = ["id": songID, "level": level]
        let scope = Self.cacheKey(path: "/song/url/v1", query: query, cookie: cookie)
        if forceRefresh {
            reachCache.removeValue(forKey: scope)
            removeResponse(forKey: scope)
            #if os(macOS)
            for source in Self.matchSources {
                removeResponse(forKey: Self.matchCacheKey(query: query, source: source, cookie: cookie))
            }
            #endif
        }
        let attempt = UUID()
        let generation = responseCacheGeneration
        playbackRequests[scope] = attempt
        defer {
            if playbackRequests[scope] == attempt { playbackRequests.removeValue(forKey: scope) }
        }

        let data = try await playbackResponse(forKey: scope) {
            try await self.request("/song/url/v1", query: query, cookie: cookie)
        }
        try Task.checkCancellation()
        let json = try parseJSON(data)
        try checkPlaybackCode(json["code"] as? Int)
        guard let first = (json["data"] as? [[String: Any]])?.first else { throw MusicError.invalidResponse }
        let trackCode = first["code"] as? Int
        let denied = trackCode.map { [-110, 401, 403].contains($0) } ?? false
        if !denied, trackCode != 404 { try checkPlaybackCode(trackCode) }

        var standard: PlayableURL?
        var standardCDNError: MusicError?
        if !denied, let value = first["url"] as? String, let url = streamURL(value) {
            let br = first["br"] as? Int
            let preview = first["freeTrialInfo"] is [String: Any] || br == 128012 || br == 128018
            let quality = AudioQuality(
                level: Self.mapQualityLevel(first["level"] as? String),
                bitrate: br.map { $0 / 1000 }.flatMap { $0 > 0 ? $0 : nil },
                sampleRate: first["sr"] as? Int, bitDepth: nil, isActual: true,
                codec: Self.codecName((first["type"] as? String) ?? (first["encodeType"] as? String))
            )
            let playable = PlayableURL(url: url, quality: quality, isPreview: preview, sizeBytes: first["size"] as? Int)
            standard = playable
            rememberPlaybackResponse(data, key: scope, scope: scope, attempt: attempt, generation: generation)
            if !preview {
                let status = try await probeStream(url, scope: scope, attempt: attempt, generation: generation)
                if let status {
                    if (200...299).contains(status) { return playable }
                    standardCDNError = PlaybackItemError.streamHTTPError(status)
                }
            }
        } else if denied || (first["fee"] as? Int).map({ [1, 4, 8].contains($0) }) == true {
            throw MusicError.playbackAccessDenied
        }

        #if os(macOS)
        // 保留桌面已有的备用信道。标准取址的临时故障由播放器按原错误退避。
        var fallbackError: MusicError?
        for source in Self.matchSources {
            let matchKey = Self.matchCacheKey(query: query, source: source, cookie: cookie)
            do {
                let match = try await playbackResponse(forKey: matchKey) {
                    try await self.request("/song/url/match", query: ["id": songID, "source": source], cookie: cookie)
                }
                try Task.checkCancellation()
                let json = try parseJSON(match)
                try checkPlaybackCode(json["code"] as? Int)
                if let value = json["data"] as? String, let url = streamURL(value),
                   let status = try await probeStream(url, scope: scope, attempt: attempt, generation: generation),
                   (200...299).contains(status) {
                    rememberPlaybackResponse(match, key: matchKey, scope: scope, attempt: attempt, generation: generation)
                    return PlayableURL(url: url, quality: AudioQuality(level: .unknown, isActual: true))
                }
            } catch {
                let failure = MusicError.from(error)
                if Task.isCancelled || failure == .cancelled { throw MusicError.cancelled }
                if fallbackError == nil || failure.isRetryable { fallbackError = failure }
            }
        }
        #endif

        try Task.checkCancellation()
        if let standardCDNError { throw standardCDNError }
        // 仅在预检未取得明确拒绝时，把标准地址交给 AVPlayer。
        if let standard { return standard }
        #if os(macOS)
        if let fallbackError { throw fallbackError }
        #endif
        if trackCode == 404 { throw MusicError.songUnavailable(reason: "网易云未提供该歌曲的音源") }
        throw MusicError.noPlayableURL
    }

    private static let matchSources = ["unm", "gdmusic"]

    private static func matchCacheKey(query: [String: String], source: String, cookie: String?) -> String {
        cacheKey(path: "/song/url/match", query: query.merging(["source": source]) { _, new in new }, cookie: cookie)
    }

    private func checkPlaybackCode(_ code: Int?) throws {
        guard let code, code != 200 else { return }
        if code == 429 || code == 405 { throw MusicError.rateLimited }
        if [301, 401, 403].contains(code) {
            if code != 301 { noteSessionRejection() }
            throw MusicError.apiError(code: code, message: "网易云拒绝了播放地址请求")
        }
        throw MusicError.apiError(code: code, message: "播放地址请求失败")
    }

    private func streamURL(_ value: String) -> URL? {
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        if url.scheme?.lowercased() == "https" { return url }
        guard url.scheme?.lowercased() == "http", var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    private var playbackRequests: [String: UUID] = [:]
    private struct ReachabilityEntry {
        let url: URL
        let status: Int
        let expiresAt: Date
    }
    private var reachCache: [String: ReachabilityEntry] = [:]

    private func removeResponse(forKey key: String) {
        if let entry = responseCache.removeValue(forKey: key) { responseCacheBytes -= entry.data.count }
    }

    private func playbackResponse(forKey key: String, load: () async throws -> Data) async throws -> Data {
        if let cached = cachedResponse(forKey: key) { return cached }
        return try await load()
    }

    private func rememberPlaybackResponse(_ data: Data, key: String, scope: String, attempt: UUID, generation: Int) {
        guard playbackRequests[scope] == attempt, !Task.isCancelled, cachedResponse(forKey: key) == nil else { return }
        cacheResponse(data, forKey: key, ttl: 240, generation: generation)
    }

    /// 只读取响应头，避免忽略 Range 的 CDN 让预检变成整曲下载。
    private func probeStream(_ url: URL, scope: String, attempt: UUID, generation: Int) async throws -> Int? {
        try Task.checkCancellation()
        if let cached = reachCache[scope], cached.url == url, cached.expiresAt > Date() { return cached.status }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do {
            let status = try await playbackProbe(request)
            try Task.checkCancellation()
            if let status, (200...299).contains(status), playbackRequests[scope] == attempt, generation == responseCacheGeneration {
                if reachCache.count >= Self.responseCacheEntryLimit {
                    reachCache = reachCache.filter { $0.value.expiresAt > Date() }
                    if reachCache.count >= Self.responseCacheEntryLimit,
                       let oldest = reachCache.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
                        reachCache.removeValue(forKey: oldest.key)
                    }
                }
                reachCache[scope] = ReachabilityEntry(url: url, status: status, expiresAt: Date().addingTimeInterval(180))
            }
            return status
        } catch {
            if Task.isCancelled || MusicError.from(error) == .cancelled { throw MusicError.cancelled }
            return nil
        }
    }

    private func playbackCookie() throws -> String {
        if let playbackTransport { return playbackTransport.cookie() }
        return try Self.loadLoginCookie() ?? ""
    }

    private func playbackProbe(_ request: URLRequest) async throws -> Int? {
        if let playbackTransport { return try await playbackTransport.probe(request) }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        return (response as? HTTPURLResponse)?.statusCode
    }

    // MARK: - 歌词

    public func fetchLyrics(songID: String) async throws -> LyricResult {
        let cookie = try Self.loadLoginCookie() ?? ""
        let data = try await request("/lyric/new", query: ["id": songID], cookie: cookie, cacheTTL: 1800)
        let json = try parseJSON(data)

        let lrc = (json["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
        let tlyric = (json["tlyric"] as? [String: Any])?["lyric"] as? String
        let romalrc = (json["romalrc"] as? [String: Any])?["lyric"] as? String
        let yrc = (json["yrc"] as? [String: Any])?["lyric"] as? String

        let isPureMusic = lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (yrc?.isEmpty ?? true)

        // 优先使用逐字 YRC
        if let yrcText = yrc, !yrcText.isEmpty {
            let lines = LRCParser.parseYRC(yrcText, translation: tlyric, romanization: romalrc)
            return LyricResult(lines: lines, hasWordTiming: true, isPureMusic: false)
        }

        let lines = LRCParser.parse(lrc, translation: tlyric, romanization: romalrc)
        return LyricResult(lines: lines, hasWordTiming: false, isPureMusic: isPureMusic)
    }

    // MARK: - 用户数据

    public func fetchUserPlaylists() async throws -> [Playlist] {
        try await fetchUserPlaylists(forceRefresh: false)
    }

    public func fetchUserPlaylists(forceRefresh: Bool) async throws -> [Playlist] {
        guard let cookie = try Self.loadLoginCookie() else { throw MusicError.notLoggedIn }
        guard let userID = try KeychainStore.shared.load(for: .neteaseUserID) else { throw MusicError.notLoggedIn }
        // 必须显式给 limit：上游 `user_playlist.js` 默认 `limit || 30`，
        // 不传就只返回前 30 个歌单 —— 超过 30 个的用户永远看不到后面的
        // （侧栏、我的音乐、添加到歌单全部少一截），且没有任何提示。
        let data = try await request(
            "/user/playlist",
            query: ["uid": userID, "limit": "1000"],
            cookie: cookie,
            cacheTTL: forceRefresh ? nil : 120,
            cacheIntent: forceRefresh ? .userRefresh : .normal
        )
        let json = try parseJSON(data)
        guard let playlists = json["playlist"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return playlists.map { Self.mapPlaylist($0) }
    }

    /// 喜欢列表的**全量**歌曲 id。
    ///
    /// 这是判断「心形是否点亮」的唯一依据，必须完整：早期实现只取前 500 个 id
    /// 去查详情，导致 likedIDs 只有 500 项，排在 501 名之后的歌被误判为未收藏，
    /// 表现为「点了收藏没反应 / 加不进去」。
    /// 这里只取 id（2808 个约 60KB），很轻，不需要 song/detail。
    public func fetchLikedSongIDs() async throws -> [String] {
        try await fetchLikedSongIDs(forceRefresh: false)
    }

    public func fetchLikedSongIDs(forceRefresh: Bool) async throws -> [String] {
        guard let cookie = try Self.loadLoginCookie() else { throw MusicError.notLoggedIn }
        guard let userID = try KeychainStore.shared.load(for: .neteaseUserID) else { throw MusicError.notLoggedIn }
        let data = try await request(
            "/likelist", query: ["uid": userID], cookie: cookie,
            cacheTTL: forceRefresh ? nil : 60,
            cacheIntent: forceRefresh ? .userRefresh : .normal
        )
        let json = try parseJSON(data)
        guard let ids = json["ids"] as? [Int64] else { throw MusicError.invalidResponse }
        return ids.map(String.init)
    }

    /// `/song/detail` 单次 ids 的上限，拼接过长会超出 URL 长度限制
    private static let detailBatchSize = 500

    /// 喜欢列表的完整曲目（分批拉取，用于列表展示）。
    /// 2808 首约 6 批；List 是懒加载的，不会一次性构建所有行。
    public func fetchLikedSongs() async throws -> [Song] {
        let ids = try await fetchLikedSongIDs()
        return try await fetchLikedSongs(ids: ids, forceRefresh: false)
    }

    /// 复用已经取得的 id，避免用户下拉刷新一次却重复请求 `/likelist`。
    public func fetchLikedSongs(ids: [String], forceRefresh: Bool) async throws -> [Song] {
        guard !ids.isEmpty else { return [] }
        let cookie = try Self.loadLoginCookie()

        var result: [Song] = []
        result.reserveCapacity(ids.count)
        // 保持 /likelist 的 id 顺序 —— 那就是用户的收藏时间序
        for start in stride(from: 0, to: ids.count, by: Self.detailBatchSize) {
            let end = min(start + Self.detailBatchSize, ids.count)
            let batch = Array(ids[start..<end])
            let detailData = try await request(
                "/song/detail", query: ["ids": batch.joined(separator: ",")],
                cookie: cookie, cacheTTL: forceRefresh ? nil : 300,
                cacheIntent: forceRefresh ? .userRefresh : .normal
            )
            guard let songs = (try parseJSON(detailData)["songs"] as? [[String: Any]]) else {
                // 跳过这一批会得到缺了一段的列表，还会被当成完整结果写进缓存
                throw MusicError.invalidResponse
            }
            result.append(contentsOf: songs.compactMap { Self.mapSong($0) })
        }
        return result
    }

    public func likeSong(id: String, like: Bool) async throws {
        let cookie = try Self.loadLoginCookie() ?? ""
        guard !cookie.isEmpty else { throw MusicError.notLoggedIn }
        guard let userID = try KeychainStore.shared.load(for: .neteaseUserID), !userID.isEmpty else {
            throw MusicError.notLoggedIn
        }
        // 走 `/song/like`（eapi），不再走 `/like`（weapi `/api/radio/like`）。
        //
        // 原因：weapi 写接口在辅助进程**匿名标识注册失败**时会被网易云按风控
        // 拒掉，症状是稳定返回 `code 301`（实测：辅助进程启动时
        // `register_anonimous` 抛 "xeapi public key is missing"，
        // 同一实例上 /like 连续三次 301，而 /user/account、/likelist 全都 200）。
        // eapi 那条在同一 cookie 下实测 200，且不依赖 weapi 的客户端标识。
        //
        // 参数名是 module 里定的：`song_like.js` 读 `query.id`/`query.uid`，
        // 映射到上游 data 的 `trackId`/`userid`。
        let data = try await request("/song/like", query: [
            "id": id, "uid": userID, "like": like ? "true" : "false",
        ], cookie: cookie, method: "POST")
        let json = try parseJSON(data)
        guard let code = json["code"] as? Int, code == 200 else {
            throw MusicError.apiError(code: json["code"] as? Int ?? -1,
                                     message: Self.likeFailureMessage(json))
        }
        // 收藏状态变化会反映到歌单曲目元数据与用户歌单计数，
        // 只清 /likelist 会让这些最长 300s 不更新
        invalidateCache(pathPrefixes: ["/likelist", "/song/detail", "/user/playlist", "/playlist/detail"])
    }

    public func fetchRecommendPlaylists() async throws -> [Playlist] {
        let cookie = try Self.loadLoginCookie() ?? ""
        let data = try await request("/personalized", query: ["limit": "20"], cookie: cookie, cacheTTL: 600)
        let json = try parseJSON(data)
        guard let result = json["result"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return result.map { Self.mapPlaylist($0) }
    }

    public func fetchDailyRecommendSongs() async throws -> [Song] {
        guard let cookie = try Self.loadLoginCookie() else { throw MusicError.notLoggedIn }
        let data = try await request("/recommend/songs", cookie: cookie, cacheTTL: 300)
        let json = try parseJSON(data)
        guard let dataDict = json["data"] as? [String: Any],
              let dailySongs = dataDict["dailySongs"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return dailySongs.compactMap { Self.mapSong($0) }
    }

    // MARK: - 电台（DJ / 播客）

    /// 电台分类。注意响应是**顶层** `categories`，不在 result/data 里。
    public func fetchRadioCategories() async throws -> [RadioCategory] {
        let data = try await request("/dj/catelist", cacheTTL: 3600)
        let json = try parseJSON(data)
        guard let categories = json["categories"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return categories.compactMap { dict in
            guard let name = dict["name"] as? String else { return nil }
            let id = String(describing: dict["id"] ?? "")
            // 二级分类名，用于 dj/hot?cat=
            let subs = (dict["sub"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String } ?? []
            return RadioCategory(id: id, name: name, subCategories: subs)
        }
    }

    /// 精选电台推荐。响应 `djRadios` 在顶层。
    public func fetchRecommendedRadios(limit: Int = 30) async throws -> [RadioStation] {
        let data = try await request("/dj/recommend", query: ["limit": String(limit)], cacheTTL: 600)
        return try parseRadioStations(data)
    }

    /// 热门电台，可按分类筛选。`categoryID` 传 nil 表示全部分类。
    public func fetchHotRadios(categoryID: String? = nil, limit: Int = 30) async throws -> [RadioStation] {
        var query = ["limit": String(limit)]
        if let categoryID, !categoryID.isEmpty { query["cat"] = categoryID }
        let data = try await request("/dj/hot", query: query, cacheTTL: 600)
        return try parseRadioStations(data)
    }

    private func parseRadioStations(_ data: Data) throws -> [RadioStation] {
        let json = try parseJSON(data)
        guard let radios = json["djRadios"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return radios.compactMap { Self.mapRadioStation($0) }
    }

    nonisolated static func mapRadioStation(_ dict: [String: Any]) -> RadioStation? {
        guard let id = dict["id"] else { return nil }
        let dj = dict["dj"] as? [String: Any] ?? [:]
        return RadioStation(
            id: String(describing: id),
            name: dict["name"] as? String ?? "未命名电台",
            coverURL: (dict["picUrl"] as? String).flatMap(URL.init),
            programCount: (dict["programCount"] as? Int) ?? 0,
            subscriberCount: (dict["subCount"] as? Int) ?? 0,
            creatorName: dj["nickname"] as? String,
            // 实测：分类字段叫 `category`（不是 categoryName）；
            // `/dj/sublist` 用 category，`/dj/hot` 用 categoryName，两个都认
            categoryName: dict["categoryName"] as? String ?? dict["category"] as? String,
            descriptionText: dict["desc"] as? String,
            // `isSub` 上游有时给 Int(1/0)、有时给 Bool，两种都认
            isSubscribed: (dict["isSub"] as? Int) == 1 || (dict["isSub"] as? Bool) == true
        )
    }

    /// 电台节目列表。
    ///
    /// 两个容易踩的坑（均已实测）：
    /// 1. 参数是 `rid` 不是 `id`（`id` 会返回「参数错误」）
    /// 2. `programs` 在**顶层**，不是 `data.programs`
    public func fetchRadioPrograms(radioID: String, page: Int = 1, limit: Int = 30) async throws -> [RadioProgram] {
        let offset = (page - 1) * limit
        let data = try await request("/dj/program", query: [
            "rid": radioID, "limit": String(limit), "offset": String(offset),
        ], cacheTTL: 300)
        let json = try parseJSON(data)
        guard let programs = json["programs"] as? [[String: Any]] else { throw MusicError.invalidResponse }
        return programs.compactMap { mapRadioProgram($0, stationName: nil) }
    }

    private func mapRadioProgram(_ dict: [String: Any], stationName: String?) -> RadioProgram? {
        guard let id = dict["id"] else { return nil }
        // 节目自带 mainSong，结构与标准歌曲一致，直接复用 mapSong
        let mainSong = dict["mainSong"] as? [String: Any]
        let song = mainSong.flatMap { Self.mapSong($0) }
        // 时长是毫秒；节目级 duration 优先，缺失时取歌曲的
        let durationMs = (dict["duration"] as? Int)
            ?? (mainSong?["duration"] as? Int)
            ?? 0
        return RadioProgram(
            id: String(describing: id),
            title: dict["name"] as? String ?? song?.title ?? "未命名节目",
            // 节目封面实测常为空，回退用主音频的专辑封面
            coverURL: (dict["coverImgUrl"] as? String).flatMap(URL.init) ?? song?.coverURL,
            duration: TimeInterval(durationMs) / 1000,
            createTime: (dict["createTime"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0 / 1000)) },
            playCount: (dict["playCount"] as? Int) ?? 0,
            stationName: stationName,
            song: song
        )
    }

    // MARK: - 网络请求基础

    /// 发起请求。
    ///
    /// `method` 默认 GET。**写操作必须显式传 "POST"**：
    /// 网易云对 `/like` 这类写接口用 GET 调用时会返回
    /// `code: 524 / 当前环境异常，已取消喜欢` —— 同一首歌、同一 cookie，
    /// POST 返回 200 而 GET 返回 524。请求方法错了会被当成风控请求而静默拒绝。
    func request(
        _ path: String,
        query: [String: String] = [:],
        cookie: String? = nil,
        cacheTTL: TimeInterval? = nil,
        method: String = "GET",
        /// 普通浏览保留两层缓存；用户刷新与实时读取必须明确越过它们。
        cacheIntent: NetworkCacheIntent = .normal,
        /// 只有旁证探针自己要传 false：否则探针返回 301 会再次触发探针，递归下去。
        noteAuthRejection: Bool = true
    ) async throws -> Data {
        let isPlaybackURL = path == "/song/url/v1" || path == "/song/url/match"
        if isPlaybackURL, let playbackTransport {
            return try await playbackTransport.request(path, query, cookie)
        }
        let cacheKey = Self.cacheKey(path: path, query: query, cookie: cookie)
        let cacheGeneration = responseCacheGeneration
        // 写操作永远不读缓存
        if method == "GET", cacheIntent == .normal, let ttl = cacheTTL, ttl > 0,
           let cached = cachedResponse(forKey: cacheKey) {
            return cached
        }

        do {
            #if os(iOS)
            let data: Data
            do {
                data = try await NeteaseDirectTransport.shared.mobileRequest(path, query: query, cookie: cookie)
            } catch let error as MusicError {
                if case .apiError(let code, _) = error, [301, 401, 403].contains(code), noteAuthRejection {
                    noteSessionRejection()
                }
                throw error
            }
            #else
            try await helper.startIfNeeded()
            let url = try await helper.makeURL(path: path, query: query)
            var request = URLRequest(url: url)
            if Self.shouldBypassHelperCache(isPlaybackURL: isPlaybackURL, intent: cacheIntent) {
                // 播放地址与显式刷新都不能命中 Node 的两分钟 apicache。
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("true", forHTTPHeaderField: "X-ApiCache-Bypass")
            }
            request.httpMethod = method
            if method == "POST" {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
            await helper.applyAuth(to: &request)

            // 通过自定义 header 传递 cookie，由辅助进程注入转发，避免出现在 URL 中
            if let cookie = cookie, !cookie.isEmpty {
                request.setValue(cookie, forHTTPHeaderField: "X-CT-Cookie")
            }

            let (data, response) = try await helperSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw MusicError.invalidResponse }
            // 301/403 都不是「会话失效」的证据，只是一个接口在说「我这儿没登录」。
            // 详见 SessionExpiryGuard：这里只抛普通接口错 + 记一次疑似，
            // 真正清登录态要等 /user/account 探针也失败。
            if http.statusCode == 301 || http.statusCode == 403 {
                if noteAuthRejection { noteSessionRejection() }
                throw MusicError.apiError(
                    code: http.statusCode,
                    message: "网易云拒绝了这次请求（可能被风控），稍后重试"
                )
            }
            // 401 在这套 helper 里只有一个来源：X-CT-Token 不匹配
            // （server.js:198-210），即辅助进程重启竞态 —— 与网易云会话无关，
            // 所以只提示本地服务鉴权失败，绝不能牵连用户的登录态。
            // 网易云自己的 401 会带 body `code`，helper 的只有 `error`。
            let errorBody = (200...299).contains(http.statusCode)
                ? nil : (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if http.statusCode == 401, errorBody?["code"] == nil { throw MusicError.helperAuthFailed }
            if http.statusCode == 429 { throw MusicError.rateLimited }
            guard (200...299).contains(http.statusCode) else {
                // helper 会把网易云的 body code 映射成 HTTP 状态码，真正的原因在 body 里
                throw MusicError.apiError(
                    code: http.statusCode,
                    message: Self.httpFailureMessage(path: path, status: http.statusCode, body: errorBody)
                )
            }
            #endif
            // 同样地，HTTP 200 + body code 301 也只是「这个接口说没登录」。
            // 会话失效的错误响应都是小包；大响应（如 100 首曲目）跳过整包反序列化，
            // 避免这里 JSONSerialization 一遍、调用方 parseJSON 再一遍的双重开销
            if data.count <= 64 * 1024,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["code"] as? Int) == 301 {
                if noteAuthRejection { noteSessionRejection() }
                throw MusicError.apiError(code: 301, message: "该接口要求重新登录后才能访问")
            }
            if method == "GET", cacheIntent == .normal, let ttl = cacheTTL, ttl > 0 {
                cacheResponse(data, forKey: cacheKey, ttl: ttl, generation: cacheGeneration)
            }
            return data
        } catch let error as URLError where error.code == .cancelled {
            throw MusicError.cancelled
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
            throw MusicError.networkUnavailable
        } catch {
            // 走归一化：URLError 的语义（超时/断网/取消）不再被 localizedDescription 抹掉，
            // 且文案不再随系统语言变化
            throw MusicError.from(error)
        }
    }


    nonisolated static func httpFailureMessage(path: String, status: Int, body: [String: Any]?) -> String {
        guard let body else { return "HTTP \(status)" }
        if path == "/song/like" { return likeFailureMessage(body) }
        for key in ["message", "msg"] {
            if let text = body[key] as? String, !text.isEmpty { return text }
        }
        return "HTTP \(status)"
    }

    func parseJSON(_ data: Data) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MusicError.invalidResponse
        }
        return json
    }

    // MARK: - 会话失效判定

    /// 疑似计数与定罪闸门。放在 actor 上天然被隔离，不需要额外加锁。
    private var sessionGuard = SessionExpiryGuard()

    nonisolated static func shouldBypassHelperCache(
        isPlaybackURL: Bool, intent: NetworkCacheIntent
    ) -> Bool {
        isPlaybackURL || intent.bypassesBackend
    }

    nonisolated static func sessionFingerprint(cookie: String) -> String {
        SHA256.hash(data: Data(cookie.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 记一次「有接口说没登录」，必要时在后台打旁证探针。
    /// internal 也让离线契约测试能用合成探针驱动真实状态机。
    func noteSessionRejection() {
        guard sessionGuard.noteRejection() == .probeSession,
              let ticket = sessionGuard.activeProbe else { return }
        guard let cookie = try? Self.loadLoginCookie(),
              let accountID = try? KeychainStore.shared.load(for: .neteaseUserID),
              !accountID.isEmpty else {
            _ = sessionGuard.resolveProbe(ticket: ticket, verdict: .indeterminate)
            return
        }
        let fingerprint = Self.sessionFingerprint(cookie: cookie)
        Task { [weak self] in
            await self?.confirmSessionWithProbe(
                ticket: ticket, cookie: cookie, accountID: accountID, cookieFingerprint: fingerprint
            )
        }
    }

    nonisolated static func classifyProbeResponse(_ data: Data) -> SessionExpiryGuard.ProbeVerdict {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .indeterminate
        }
        if json["code"] as? Int == 301 { return .unauthenticated }
        if let account = json["account"] as? [String: Any], let rawID = account["id"] {
            let id = String(describing: rawID)
            return !id.isEmpty && !(rawID is NSNull) ? .alive : .indeterminate
        }
        // 只有响应明确带 account:null 才是未登录证据；缺键或类型损坏都不能定罪。
        if json.keys.contains("account"), json["account"] is NSNull { return .unauthenticated }
        return .indeterminate
    }

    nonisolated static func classifyProbeError(_ error: Error) -> SessionExpiryGuard.ProbeVerdict {
        guard let error = error as? MusicError else { return .indeterminate }
        switch error {
        case .notLoggedIn, .sessionExpired: return .unauthenticated
        case .apiError(let code, _): return code == 301 ? .unauthenticated : .indeterminate
        default: return .indeterminate
        }
    }

    private func confirmSessionWithProbe(
        ticket: SessionExpiryGuard.ProbeTicket,
        cookie: String,
        accountID: String,
        cookieFingerprint: String
    ) async {
        let verdict: SessionExpiryGuard.ProbeVerdict
        do {
            // noteAuthRejection: false —— 探针自己返回 301 时不能再触发探针。
            let data: Data
            if let sessionProbeTransport {
                data = try await sessionProbeTransport.request(cookie)
            } else {
                data = try await request(
                    "/user/account", cookie: cookie, cacheIntent: .realtime,
                    noteAuthRejection: false
                )
            }
            verdict = Self.classifyProbeResponse(data)
        } catch {
            verdict = Self.classifyProbeError(error)
        }

        switch sessionGuard.resolveProbe(ticket: ticket, verdict: verdict) {
        case .sessionAlive:
            CTLog.general.info("单接口返回 301/403，但 /user/account 探针正常 —— 判定为风控拒绝，保留登录态")
        case .sessionIndeterminate:
            CTLog.general.info("/user/account 暂时不可判定，保留登录态并允许后续重试")
        case .sessionExpired:
            // resolveProbe 已验证探针仍属于当前会话；通知再携带身份供投递边界复核。
            CTLog.security.warning("/user/account 明确返回未登录，判定当前会话失效")
            clearCache()
            let notice = SessionExpiryGuard.ExpiryNotice(
                accountID: accountID,
                cookieFingerprint: cookieFingerprint,
                sessionGeneration: ticket.sessionGeneration
            )
            NotificationCenter.default.post(name: .clearToneSessionExpired, object: notice)
        case .ignore, .probeSession:
            break
        }
    }

    // MARK: - 缓存维护

    nonisolated static func cacheKey(path: String, query: [String: String], cookie: String?) -> String {
        let queryPart = query.sorted { $0.key < $1.key }
            // 长度前缀避免关键词里的 & 或 = 与 query 分隔符碰撞。
            .map { "\($0.key.utf8.count):\($0.key)\($0.value.utf8.count):\($0.value)" }
            .joined(separator: "&")
        let scope: String
        if let cookie, !cookie.isEmpty {
            // 不把凭据原文放进缓存键；不同账号/会话必须有不同的缓存空间。
            scope = SHA256.hash(data: Data(cookie.utf8)).map { String(format: "%02x", $0) }.joined()
        } else {
            scope = "anon"
        }
        return "\(path)?\(queryPart)|\(scope)"
    }

    func cachedResponse(forKey key: String) -> Data? {
        guard let entry = responseCache[key], entry.expiresAt > Date() else { return nil }
        return entry.data
    }

    func cacheResponse(_ data: Data, forKey key: String, ttl: TimeInterval, generation: Int) {
        guard generation == responseCacheGeneration, ttl > 0 else { return }
        responseCacheBytes += data.count - (responseCache[key]?.data.count ?? 0)
        responseCache[key] = CacheEntry(data: data, expiresAt: Date().addingTimeInterval(ttl))
        enforceResponseCacheLimits()
    }

    private func pruneExpiredCache() {
        let now = Date()
        let before = responseCache
        responseCache = responseCache.filter { $0.value.expiresAt > now }
        responseCacheBytes -= before.reduce(0) { sum, entry in
            responseCache[entry.key] == nil ? sum + entry.value.data.count : sum
        }
        if responseCacheBytes < 0 { responseCacheBytes = 0 }
    }

    /// 硬上限：先清过期，再按最接近过期优先淘汰，直到同时满足条数与字节预算。
    /// 过期项每次都清（一次 filter，开销可忽略）：它们虽然不会被读取命中，
    /// 但不清理就会一直占着内存与字节预算。
    private func enforceResponseCacheLimits() {
        pruneExpiredCache()
        guard responseCache.count > Self.responseCacheEntryLimit
                || responseCacheBytes > Self.responseCacheByteLimit else { return }
        let ordered = responseCache.sorted { $0.value.expiresAt < $1.value.expiresAt }
        for (key, entry) in ordered {
            if responseCache.count <= Self.responseCacheEntryLimit,
               responseCacheBytes <= Self.responseCacheByteLimit { break }
            responseCache.removeValue(forKey: key)
            responseCacheBytes -= entry.data.count
        }
    }

    /// 按路径前缀失效缓存（写操作后调用）。
    /// 缓存键形如 "/path?query|auth"，直接 hasPrefix 会误伤：
    /// "/like" 会连带清掉 "/likelist"，"/user/playlist" 与 "/user/playlist/..." 互相误伤。
    public func invalidateCache(pathPrefixes: [String]) {
        responseCacheGeneration += 1
        // 歌单曲目缓存（`playlistTrackCache`）与响应缓存是两套。加/删歌、收藏/取消
        // 收藏歌单之后只清响应缓存不够：`PlaylistDetailView` 优先读 `cachedPlaylistTracks`，
        // 不清它用户就会看到「加了但歌单没变」。键是歌单 id、前缀里拿不到 id，
        // 所以命中歌单相关前缀时整块清掉。
        if pathPrefixes.contains(where: { $0 == "/playlist/track/all" || $0 == "/playlist/detail" }) {
            playlistTrackCache.removeAll()
        }
        for prefix in pathPrefixes {
            let hit = responseCache.keys.filter {
                let path = Self.path(ofCacheKey: $0)
                return path == prefix || path.hasPrefix(prefix + "/")
            }
            for key in hit {
                responseCacheBytes -= responseCache[key]?.data.count ?? 0
                responseCache.removeValue(forKey: key)
            }
        }
        if responseCacheBytes < 0 { responseCacheBytes = 0 }
    }

    /// 从缓存键里取出路径部分。注意两种分隔符都要处理：
    /// 有 query 时是 "/path?query|auth"，无 query 时是 "/path|auth" ——
    /// 只按 "?" 切分会让无 query 的键（如 "/likelist|auth"）永远匹配不上前缀。
    private static func path(ofCacheKey key: String) -> String {
        guard let cut = key.firstIndex(where: { $0 == "?" || $0 == "|" }) else { return key }
        return String(key[key.startIndex..<cut])
    }

    public func invalidateCache(pathPrefix: String) {
        invalidateCache(pathPrefixes: [pathPrefix])
    }

    /// 清空全部缓存（退出登录、会话失效等）
    public func clearCache() {
        responseCacheGeneration += 1
        responseCache.removeAll()
        responseCacheBytes = 0
        reachCache.removeAll()
        // 账号切换/退出必须连歌单曲目缓存一起清：否则 B 账号会看到 A 账号
        // 留下的、同一歌单 id 的曲目快照。
        playlistTrackCache.removeAll()
    }

    // MARK: - 模型映射
    //
    // 全部是**纯函数**，因此标 `nonisolated static`：
    // 1. 不碰 actor 状态，隔离没有意义；
    // 2. 调用方（含单元测试）不必把非 Sendable 的 `[String: Any]`
    //    跨隔离边界传进来 —— Swift 6 会把那判成 data race。

    nonisolated static func mapSong(_ dict: [String: Any]) -> Song? {
        guard let id = dict["id"] else { return nil }
        let idString = String(describing: id)
        let title = dict["name"] as? String ?? "未知歌曲"

        let artists = (dict["ar"] as? [[String: Any]]) ?? (dict["artists"] as? [[String: Any]]) ?? []
        let artistModels = artists.map { Self.mapArtist($0) }

        var album: Album?
        if let al = dict["al"] as? [String: Any] {
            album = Self.mapAlbum(al)
        } else if let albumDict = dict["album"] as? [String: Any] {
            album = Self.mapAlbum(albumDict)
        }

        let duration = (Self.number(dict["dt"]) ?? Self.number(dict["duration"]) ?? 0) / 1000.0
        // 三个来源都要认：/song/detail 给 al.picUrl，搜索简要给 album.picUrl，
        // 而 /personalized/newsong 把封面放在**顶层** picUrl
        let coverURL = (dict["al"] as? [String: Any])?["picUrl"] as? String
            ?? (dict["album"] as? [String: Any])?["picUrl"] as? String
            ?? dict["picUrl"] as? String

        let st = dict["st"] as? Int ?? 0
        let isPlayable = st >= 0
        var unavailableReason: String?
        if !isPlayable { unavailableReason = "歌曲已下架" }

        return Song(
            id: idString, title: title, artists: artistModels, album: album,
            duration: duration, coverURL: coverURL.flatMap(URL.init),
            isPlayable: isPlayable, unavailableReason: unavailableReason,
            source: .netease
        )
    }

    nonisolated static func mapArtist(_ dict: [String: Any]) -> Artist {
        let id = String(describing: dict["id"] ?? "0")
        let name = dict["name"] as? String ?? "未知歌手"
        // 四个来源字段都认：/simi/artist 与 /artist/album 给 picUrl / img1v1Url，
        // 而 /artist/detail（`/api/artist/head/info/get`）给的是 cover / avatar。
        // 少了任何一个来源，歌手页就会退回那个写死的 person.fill 圆盘。
        let avatarURL = (dict["picUrl"] as? String)
            ?? (dict["img1v1Url"] as? String)
            ?? (dict["cover"] as? String)
            ?? (dict["avatar"] as? String)
        let alias = (dict["alias"] as? [String]) ?? (dict["transNames"] as? [String]) ?? []
        return Artist(id: id, name: name, avatarURL: avatarURL.flatMap(URL.init), alias: alias)
    }

    nonisolated static func mapAlbum(_ dict: [String: Any]) -> Album {
        let id = String(describing: dict["id"] ?? "0")
        let name = dict["name"] as? String ?? "未知专辑"
        let coverURL = (dict["picUrl"] as? String).flatMap(URL.init)
        return Album(id: id, name: name, coverURL: coverURL)
    }

    nonisolated static func mapPlaylist(_ dict: [String: Any]) -> Playlist {
        let id = String(describing: dict["id"] ?? "0")
        let name = dict["name"] as? String ?? "未知歌单"
        let coverURL = ((dict["coverImgUrl"] as? String) ?? (dict["picUrl"] as? String)).flatMap(URL.init)
        let trackCount = dict["trackCount"] as? Int ?? 0
        let creatorDict = dict["creator"] as? [String: Any]
        let creator = creatorDict?["nickname"] as? String
        let creatorID: String? = creatorDict.flatMap { creator in
            guard let raw = creator["userId"] ?? creator["id"] else { return nil }
            let value = String(describing: raw)
            return value.isEmpty || value == "0" ? nil : value
        }
        let description = dict["description"] as? String
        let subscriptionKnown = dict.keys.contains("subscribed")
        let subscribed: Bool
        if let value = dict["subscribed"] as? Bool {
            subscribed = value
        } else if let value = dict["subscribed"] as? NSNumber {
            subscribed = value.boolValue
        } else {
            subscribed = false
        }
        let specialType = (dict["specialType"] as? Int)
            ?? (dict["specialType"] as? NSNumber)?.intValue
        return Playlist(
            id: id, name: name, coverURL: coverURL, trackCount: trackCount,
            creatorName: creator, creatorID: creatorID, descriptionText: description,
            isSubscribed: subscribed, subscriptionStateKnown: subscriptionKnown,
            specialType: specialType, source: .netease
        )
    }

    /// 从 JSON 值里取数字。
    ///
    /// 不能直接 `as? Double`：`JSONSerialization` 把整数解成 `Int` 型
    /// `NSNumber` 时，`as? Double` 会失败（Swift 不会做 Int→Double 的
    /// 有损判断），于是时长变成 0、计数变成默认值 —— 而且不报错，很难查。
    nonisolated static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as Double: return n
        case let n as Int: return Double(n)
        case let n as Int64: return Double(n)
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    nonisolated static func mapQualityLevel(_ level: String?) -> AudioQuality.QualityLevel {
        switch level {
        case "standard": return .standard
        case "higher": return .higher
        case "exhigh": return .exhigh
        case "lossless": return .lossless
        case "hires": return .hires
        default: return .unknown
        }
    }

    /// 播放源的实际编码。播放栏要显示「编码 + 码率」——
    /// 只写「极高 320k」看不出是 MP3 还是 AAC，无损也看不出是不是 FLAC。
    ///
    /// 只接受接口响应中明确的编码名称。M4A、WAV 等容器由音轨探测。
    nonisolated static func codecName(_ value: String?) -> String? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mp3": return "MP3"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "alac": return "ALAC"
        case "opus": return "OPUS"
        case "pcm": return "PCM"
        default: return nil
        }
    }
}

// MARK: - HelperProcessManager 便捷扩展
#if os(macOS)
extension HelperProcessManager {
    @MainActor
    func startIfNeeded() async throws {
        switch state {
        case .running:
            return
        case .stopped, .starting, .failed:
            // start() 内部对进行中的启动做单飞等待，避免 `.starting` 时直接返回导致首个请求失败
            try await start()
        }
    }
}

#endif
