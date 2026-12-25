import Foundation
import AVFoundation
import CryptoKit

/// 本地音乐 Provider：导入文件/文件夹、读取元数据、播放
/// 导入结果落盘持久化，重启后恢复（非沙箱环境直接存路径）
public actor LocalProvider: MusicProvider {
    public static let shared = LocalProvider()

    public let identifier = "local"
    public let displayName = "本地音乐"

    private var importedSongs: [Song] = []
    /// 曲库里记着、但此刻读不到的文件（外接硬盘没插、文件暂时读不出来）。
    /// 落盘时必须一并写回：否则下一次导入就会把它们从曲库里永久抹掉。
    private var unavailablePaths: [String] = []
    private var hasRestored = false
    /// 进行中的恢复。导入要等它，否则会拿不完整的列表覆盖磁盘上的曲库。
    private var restoreTask: Task<Void, Never>?

    public init() {}

    // MARK: - 导入

    public func importFiles(_ urls: [URL]) async throws -> [Song] {
        try await importFilesWithReport(urls).songs
    }

    func importFilesWithReport(_ urls: [URL]) async throws -> LocalImportReport {
        await ensureRestored()
        var report = LocalImportReport()
        var seen = Set(importedSongs.compactMap { $0.localFileURL?.standardizedFileURL.path })
        for url in urls {
            try Task.checkCancellation()
            guard LocalAudioFormatPolicy.supports(url) else {
                report.skipped += 1
                continue
            }
            guard seen.insert(url.standardizedFileURL.path).inserted else {
                report.skipped += 1
                continue
            }
            if let song = await parseMetadata(url: url) {
                report.songs.append(song)
            } else {
                report.failed += 1
            }
        }
        merge(report.songs)
        persistLibrary()
        return report
    }

    public func scanDirectory(_ url: URL) async throws -> [Song] {
        try await scanDirectoryWithReport(url).songs
    }

    func scanDirectoryWithReport(_ url: URL) async throws -> LocalImportReport {
        await ensureRestored()
        var report = LocalImportReport()
        var seen = Set(importedSongs.compactMap { $0.localFileURL?.standardizedFileURL.path })
        let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            guard LocalAudioFormatPolicy.supports(fileURL) else {
                report.skipped += 1
                continue
            }
            guard seen.insert(fileURL.standardizedFileURL.path).inserted else {
                report.skipped += 1
                continue
            }
            if let song = await parseMetadata(url: fileURL) {
                report.songs.append(song)
            } else {
                report.failed += 1
            }
        }
        merge(report.songs)
        persistLibrary()
        return report
    }

    /// 当前曲库（视图刷新用）
    public func allSongs() -> [Song] { importedSongs }

    /// 从磁盘恢复曲库；之后再调用时，会补回先前读不到、现在又出现的文件。
    public func restoreLibrary() async -> [Song] {
        if hasRestored {
            await retryUnavailable()
        } else {
            await ensureRestored()
        }
        return importedSongs
    }

    private func ensureRestored() async {
        guard !hasRestored else { return }
        if let restoreTask {
            await restoreTask.value
            return
        }
        let task = Task { await performRestore() }
        restoreTask = task
        await task.value
        restoreTask = nil
    }

    private func performRestore() async {
        await load(paths: PersistenceStore.shared.loadLocalLibrary())
        hasRestored = true
    }

    private func retryUnavailable() async {
        let reachable = unavailablePaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !reachable.isEmpty else { return }
        await load(paths: reachable)
    }

    private func load(paths: [String]) async {
        for path in paths {
            let folder = (path as NSString).deletingLastPathComponent
            // 目录还在而文件没了，才是真的被删掉；目录也不在多半是硬盘没挂载，要留着
            if !FileManager.default.fileExists(atPath: path), FileManager.default.fileExists(atPath: folder) {
                unavailablePaths.removeAll { $0 == path }
                continue
            }
            if FileManager.default.fileExists(atPath: path),
               let song = await parseMetadata(url: URL(fileURLWithPath: path)) {
                merge([song])
            } else if !unavailablePaths.contains(path) {
                unavailablePaths.append(path)
            }
        }
    }

    /// 按路径去重合并。解析元数据要 `await`，期间可能有另一次导入先写进来。
    private func merge(_ songs: [Song]) {
        var known = Set(importedSongs.compactMap { $0.localFileURL?.standardizedFileURL.path })
        for song in songs {
            guard let path = song.localFileURL?.standardizedFileURL.path, known.insert(path).inserted else { continue }
            importedSongs.append(song)
        }
        unavailablePaths.removeAll { known.contains(URL(fileURLWithPath: $0).standardizedFileURL.path) }
    }

    private func persistLibrary() {
        PersistenceStore.shared.saveLocalLibrary(
            importedSongs.compactMap { $0.localFileURL?.path } + unavailablePaths
        )
    }

    /// 稳定的曲目 ID：基于规范化路径的 SHA-256（String.hash 每次进程启动都不同）
    private static func stableID(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func parseMetadata(url: URL) async -> Song? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        // 时长读不出来时 `CMTimeGetSeconds` 给的是 NaN / ±Infinity。
        // NaN 一旦进了 `Song.duration`，队列快照的 JSON 编码会**整份**失败
        // （详见 `PersistenceStore.makeJSONEncoder`），此后每次落盘都被吞掉。
        // iOS 侧 `MobileLocalLibrary` 一直是这么兜的，这里对齐它。
        let rawDuration = CMTimeGetSeconds(duration)
        let durationSeconds = rawDuration.isFinite ? rawDuration : 0

        var title = url.deletingPathExtension().lastPathComponent
        var artistName = "未知艺术家"
        var albumName = "未知专辑"
        var coverURL: URL?
        let fileID = Self.stableID(for: url)

        // 读取元数据
        if let metadata = try? await asset.load(.metadata) {
            for item in metadata {
                guard let key = item.commonKey?.rawValue else { continue }
                if let value = try? await item.load(.value) {
                    switch key {
                    case "title": if let s = value as? String { title = s }
                    case "artist": if let s = value as? String { artistName = s }
                    case "albumName": if let s = value as? String { albumName = s }
                    case "artwork":
                        if let data = value as? Data {
                            // 封面按稳定 ID 命名：重复解析不会产生新文件
                            let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                                .appendingPathComponent("ClearTone/LocalCovers", isDirectory: true)
                            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                            let coverFile = cacheDir.appendingPathComponent("\(fileID).jpg")
                            if !FileManager.default.fileExists(atPath: coverFile.path) {
                                try? data.write(to: coverFile)
                            }
                            coverURL = coverFile
                        }
                    default: break
                    }
                }
            }
        }

        return Song(
            id: "local-\(fileID)",
            title: title,
            artists: [Artist(id: "local-artist-\(artistName)", name: artistName)],
            album: Album(id: "local-album-\(albumName)", name: albumName, coverURL: coverURL),
            duration: durationSeconds,
            coverURL: coverURL,
            isPlayable: true,
            source: .local,
            localFileURL: url
        )
    }

    // MARK: - MusicProvider（本地不支持的操作返回空或错误）

    public func fetchQRCodeKey() async throws -> String { throw MusicError.unknown("本地音乐不支持登录") }
    public func fetchQRCodeImage(key: String) async throws -> URL { throw MusicError.unknown("本地音乐不支持登录") }
    public func checkQRCodeStatus(key: String) async throws -> QRLoginStatus { .failed("本地音乐") }
    public func logout() async throws {}
    public func fetchAccountInfo() async throws -> AccountInfo? { nil }

    public func search(query: String, type: SearchType, page: Int, limit: Int) async throws -> SearchResult {
        let filtered = importedSongs.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artistNames.localizedCaseInsensitiveContains(query)
        }
        let start = (page - 1) * limit
        let end = min(start + limit, filtered.count)
        return SearchResult(songs: start < end ? Array(filtered[start..<end]) : [], totalCount: filtered.count, hasMore: end < filtered.count)
    }

    public func fetchPlaylistDetail(id: String) async throws -> PlaylistDetail { throw MusicError.unknown("本地音乐不支持歌单") }
    public func fetchPlaylistTracks(id: String, page: Int, limit: Int) async throws -> [Song] { [] }
    public func fetchAlbumDetail(id: String) async throws -> PlaylistDetail { throw MusicError.unknown("本地音乐不支持专辑") }
    public func fetchArtistDetail(id: String) async throws -> ArtistDetail { throw MusicError.unknown("本地音乐不支持歌手") }

    public func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel) async throws -> PlayableURL {
        guard let song = importedSongs.first(where: { $0.id == songID }),
              let url = song.localFileURL else {
            throw MusicError.fileNotFound
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MusicError.fileNotFound
        }
        return PlayableURL(url: url, quality: AudioQuality(level: .unknown, isActual: true))
    }

    public func fetchLyrics(songID: String) async throws -> LyricResult {
        LyricResult(lines: [], hasWordTiming: false, isPureMusic: true)
    }

    public func fetchUserPlaylists() async throws -> [Playlist] { [] }
    public func fetchLikedSongs() async throws -> [Song] { [] }
    public func likeSong(id: String, like: Bool) async throws {}
    public func fetchRecommendPlaylists() async throws -> [Playlist] { [] }
    public func fetchDailyRecommendSongs() async throws -> [Song] { [] }
}
