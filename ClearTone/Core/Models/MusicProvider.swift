import Foundation

/// 统一的音乐数据提供方协议，隔离上游差异（真实网易云 / 本地）
public protocol MusicProvider: Sendable {
    var identifier: String { get }
    var displayName: String { get }

    // MARK: - 认证
    func fetchQRCodeKey() async throws -> String
    func fetchQRCodeImage(key: String) async throws -> URL
    func checkQRCodeStatus(key: String) async throws -> QRLoginStatus
    func logout() async throws
    func fetchAccountInfo() async throws -> AccountInfo?

    // MARK: - 内容
    func search(query: String, type: SearchType, page: Int, limit: Int) async throws -> SearchResult
    func fetchPlaylistDetail(id: String) async throws -> PlaylistDetail
    /// 同上，但可要求绕过响应缓存。下拉刷新与后台校准用 —— 否则 300 秒内
    /// 的「刷新」会由响应缓存直接作答，手势看起来毫无反应。
    func fetchPlaylistDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail
    func fetchPlaylistTracks(id: String, page: Int, limit: Int) async throws -> [Song]
    func fetchPlaylistTracks(id: String, page: Int, limit: Int, forceRefresh: Bool) async throws -> [Song]
    /// 同一加载周期内按有序 id 取一页，避免每页重新读完整详情。
    func fetchPlaylistTracks(
        id: String, page: Int, limit: Int, forceRefresh: Bool,
        orderedTrackIDs: [String]?
    ) async throws -> [Song]
    func fetchAlbumDetail(id: String) async throws -> PlaylistDetail
    func fetchAlbumDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail
    func fetchArtistDetail(id: String) async throws -> ArtistDetail
    func fetchArtistDetail(id: String, forceRefresh: Bool) async throws -> ArtistDetail
    func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel) async throws -> PlayableURL
    func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel, forceRefresh: Bool) async throws -> PlayableURL
    func fetchLyrics(songID: String) async throws -> LyricResult
    func fetchUserPlaylists() async throws -> [Playlist]
    func fetchLikedSongs() async throws -> [Song]
    func likeSong(id: String, like: Bool) async throws
    func fetchRecommendPlaylists() async throws -> [Playlist]
    func fetchDailyRecommendSongs() async throws -> [Song]

    // MARK: - 账号生命周期

    /// 全量收藏 id。心形状态靠它判断，必须完整 —— 详情列表可能只装得下一小部分。
    ///
    /// 默认从详情列表推导，够用但慢；有批量接口的实现（网易云 `/likelist`）应覆盖。
    func fetchLikedSongIDs() async throws -> [String]
}

public extension MusicProvider {
    func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel, forceRefresh: Bool) async throws -> PlayableURL {
        try await fetchPlayableURL(songID: songID, quality: quality)
    }

    func fetchLikedSongIDs() async throws -> [String] {
        try await fetchLikedSongs().map(\.id)
    }

    func fetchPlaylistTracks(
        id: String, page: Int, limit: Int, forceRefresh: Bool,
        orderedTrackIDs: [String]?
    ) async throws -> [Song] {
        try await fetchPlaylistTracks(
            id: id, page: page, limit: limit, forceRefresh: forceRefresh
        )
    }

    // `forceRefresh` 变体的默认实现直接忽略该参数：桩 Provider 没有缓存，
    // 两者语义等价。有响应缓存的实现（网易云）各自覆盖为真正绕过缓存。

    func fetchPlaylistDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail {
        try await fetchPlaylistDetail(id: id)
    }

    func fetchPlaylistTracks(id: String, page: Int, limit: Int, forceRefresh: Bool) async throws -> [Song] {
        try await fetchPlaylistTracks(id: id, page: page, limit: limit)
    }

    func fetchAlbumDetail(id: String, forceRefresh: Bool) async throws -> PlaylistDetail {
        try await fetchAlbumDetail(id: id)
    }

    func fetchArtistDetail(id: String, forceRefresh: Bool) async throws -> ArtistDetail {
        try await fetchArtistDetail(id: id)
    }
}

public enum QRLoginStatus: Sendable {
    case waitingScan
    case scannedWaitingConfirm
    case success(cookie: String)
    case expired
    case failed(String)
}

public struct AccountInfo: Sendable, Codable {
    public var userID: String
    public var nickname: String
    public var avatarURL: URL?
    public var isVIP: Bool
    public init(userID: String, nickname: String, avatarURL: URL? = nil, isVIP: Bool = false) {
        self.userID = userID; self.nickname = nickname; self.avatarURL = avatarURL; self.isVIP = isVIP
    }
}

public enum SearchType: String, Sendable, CaseIterable {
    case song = "单曲"
    case artist = "歌手"
    case album = "专辑"
    case playlist = "歌单"
}

public struct SearchResult: Sendable {
    public var songs: [Song]
    public var artists: [Artist]
    public var albums: [Album]
    public var playlists: [Playlist]
    public var totalCount: Int
    public var hasMore: Bool
    // 有后续页但本页全部重复时，只允许用户手动继续翻页。
    var lastPageWasDuplicate = false

    public init(songs: [Song] = [], artists: [Artist] = [], albums: [Album] = [], playlists: [Playlist] = [], totalCount: Int = 0, hasMore: Bool = false) {
        self.songs = songs; self.artists = artists; self.albums = albums; self.playlists = playlists; self.totalCount = totalCount; self.hasMore = hasMore
    }

    /// 四种结果全空才算「没搜到」。
    ///
    /// 早期只判断 songs 是否为空，于是「搜专辑有结果、但当前类型是单曲」
    /// 会被判成无结果而显示空白页。
    public var isEmpty: Bool {
        songs.isEmpty && artists.isEmpty && albums.isEmpty && playlists.isEmpty
    }
}

public struct PlaylistDetail: Sendable {
    public var playlist: Playlist
    public var tracks: [Song]
    public var totalTrackCount: Int
    /// 上游是否明确提供了 `trackCount` 或 `trackIds`。明确空表与缺字段
    /// 必须在缓存校准时分清：前者应清空旧清单，后者应保留缓存等待重试。
    public var hasTrackManifest: Bool
    /// 本次详情响应里的有序 trackIds。仅在字段真实存在时非 nil；
    /// 同一次加载周期复用它可避免每页都重新请求完整 `/playlist/detail`。
    public var orderedTrackIDs: [String]?
    /// 专辑的艺人 id。歌单没有这个概念，所以是 optional。
    ///
    /// 之前专辑页那个歌手名是个 `Button(artist) { }` —— 有焦点、能点、什么都不做，
    /// 因为当时只往 `Playlist.creatorName` 里塞了名字，id 根本没地方放。
    public var artistID: String?
    public init(
        playlist: Playlist, tracks: [Song], totalTrackCount: Int,
        artistID: String? = nil, hasTrackManifest: Bool = true,
        orderedTrackIDs: [String]? = nil
    ) {
        self.playlist = playlist; self.tracks = tracks; self.totalTrackCount = totalTrackCount
        self.artistID = artistID
        self.hasTrackManifest = hasTrackManifest
        self.orderedTrackIDs = orderedTrackIDs
    }
}

public struct ArtistDetail: Sendable {
    public var artist: Artist
    public var hotSongs: [Song]
    public var albums: [Album]
    public init(artist: Artist, hotSongs: [Song], albums: [Album]) {
        self.artist = artist; self.hotSongs = hotSongs; self.albums = albums
    }
}

public struct LyricResult: Sendable {
    public var lines: [LyricLine]
    public var hasWordTiming: Bool
    public var isPureMusic: Bool
    public init(lines: [LyricLine], hasWordTiming: Bool, isPureMusic: Bool) {
        self.lines = lines; self.hasWordTiming = hasWordTiming; self.isPureMusic = isPureMusic
    }
}
