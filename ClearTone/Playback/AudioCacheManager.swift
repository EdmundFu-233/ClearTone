import AVFoundation
import Foundation

/// 音频播放缓存：
/// 把在线播放过的网易云歌曲用系统转码器转成 **128kbps OPUS（macOS：CAF 容器）/
/// AAC（iOS：M4A 容器）** 落盘，之后再次播放同一首歌时优先使用缓存，
/// 省流量且离线可播。
///
/// 说明：
/// - 编码由系统 CoreAudio 提供（macOS `afconvert -d opus`、iOS
///   `AVAssetExportPresetAppleM4A`），无需额外依赖；
/// - 采用「受约束 VBR」策略（macOS `-s 2`），目标 128kbps，实际平均码率随内容略有浮动，UI 展示实测值；
/// - 扩展名由 `cacheFileExtension` 统一决定，容器 AVPlayer 支持完整（时长 / seek 正确），缓存文件仅本机使用；
/// - 单条记录最多活 7 天（`AudioCacheRetentionPolicy`），到期后重新拉流。
@MainActor
final class AudioCacheManager: ObservableObject {
    static let shared = AudioCacheManager()

    /// 缓存元数据
    struct CacheMeta: Codable {
        var formatName: String     // 例如 "OPUS"
        var bitrateKbps: Int?      // 实测平均码率
        var sizeBytes: Int64
        var cachedAt: Date
        /// 最后一次被播放命中的时间。用于真正的 LRU 淘汰 ——
        /// 原实现只用 mtime（写入时设定），导致最常听的歌反而最早被淘汰。
        var lastAccessedAt: Date?
        var invalidated: Bool?
        var measuredOutput: Bool?

    }

    struct CachedAudio {
        let url: URL
        let bitrateKbps: Int?
    }

    /// 转码中的临时文件前缀。进程被杀时 defer 不会执行，残留文件靠这里识别并清扫。
    nonisolated private static let tempPrefix = "tmp-"

    /// 开关由设置页同步（false 时不产生新缓存，已有缓存仍可直接播放）
    var isEnabled = true

    @Published private(set) var cachedSongIDs: Set<String> = []
    @Published private(set) var cachingSongIDs: Set<String> = []

    /// 目标码率（受约束 VBR），单位 bit/s。`static` 是因为下载/转码跑在
    /// 后台任务里，读不到 MainActor 隔离的实例属性。
    nonisolated static let defaultTargetBitrate = 128_000
    enum CacheFormat: Sendable {
        case opusCAF
        case aacM4A

        var name: String { self == .aacM4A ? "AAC" : "OPUS" }
        var fileExtension: String { self == .aacM4A ? "m4a" : "caf" }

        func contains(_ url: URL) -> Bool {
            url.pathExtension.lowercased() == fileExtension
                && !url.lastPathComponent.hasPrefix(AudioCacheManager.tempPrefix)
        }

        static var platform: Self {
            #if os(iOS)
            .aacM4A
            #else
            .opusCAF
            #endif
        }
    }

    /// 缓存上限，超出后按最久未播放淘汰
    private let maxCacheBytes: Int64 = 1_500_000_000
    nonisolated static var cacheFileExtension: String { CacheFormat.platform.fileExtension }
    nonisolated static func isCacheFile(_ url: URL) -> Bool { CacheFormat.platform.contains(url) }

    /// 「清除缓存」保留正在被 AVPlayer 读取的文件。
    nonisolated static func cacheClearDeletionTargets(in urls: [URL], protecting protectedSongID: String?) -> [URL] {
        guard let protectedSongID else { return urls }
        return urls.filter { $0.deletingPathExtension().lastPathComponent != protectedSongID }
    }

    private let cacheDirectory: URL
    private let now: () -> Date
    private let format: CacheFormat
    private var index: [String: CacheMeta] = [:]

    /// 「清除缓存」代数。在途的缓存任务完成后要校验它，
    /// 否则清除之后任务又把条目写回来（幽灵条目复活）。
    private var clearGeneration = 0
    /// 播放中的缓存歌曲，淘汰时跳过，避免正在读的文件被删
    private var currentCachedSongID: String?
    /// 访问时间更新的最小间隔，避免每次播放都写 index.json
    private let accessTouchInterval: TimeInterval = 60
    /// 索引落盘的合并窗口
    private var indexDirty = false
    private var indexFlushTask: Task<Void, Never>?

    /// 下载 + 转码实现。生产走系统转码器；测试可注入桩，
    /// 以便离线驱动缓存队列（清除竞态、标记归属这类状态机只有真跑才测得到）。
    typealias CacheBuilder = @Sendable (URL, URL, Int) async throws -> (bitrateKbps: Int?, sizeBytes: Int64)
    private let buildCache: CacheBuilder

    /// 生产实例：缓存落在系统 Caches 目录
    private convenience init() {
        let base: URL
        if let testRoot = ProcessInfo.processInfo.environment["CLEARTONE_TEST_STORAGE_DIR"], !testRoot.isEmpty {
            base = URL(fileURLWithPath: testRoot, isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        }
        self.init(cacheDirectory: base.appendingPathComponent("ClearTone/AudioCache", isDirectory: true))
    }

    /// 指定缓存目录（测试注入临时目录，不碰真实的缓存目录）。
    init(
        cacheDirectory: URL, format: CacheFormat = .platform, now: @escaping () -> Date = Date.init,
        buildCache: CacheBuilder? = nil
    ) {
        self.cacheDirectory = cacheDirectory
        self.format = format
        self.now = now
        self.buildCache = buildCache ?? { source, destination, target in
            try await Self.downloadAndTranscode(sourceURL: source, destination: destination, targetBitrate: target, format: format)
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        refreshIndex()
    }

    // MARK: - 查询

    func cachedItem(for songID: String) -> CachedAudio? {
        guard let meta = meta(for: songID) else { return nil }
        let url = fileURL(for: songID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            // 文件被外部清理（系统回收缓存目录 / 用户手删）：索引项必须一起剔除。
            // 留着的话容量统计会虚高（设置页显示一个磁盘上不存在的占用），
            // 淘汰还会拿真实文件去凑一个永远降不下来的「超量」。
            dropIndexEntry(songID)
            return nil
        }
        touchAccess(songID: songID)
        return CachedAudio(url: url, bitrateKbps: meta.bitrateKbps)
    }

    /// 索引里的条目元信息。**过期条目返回 nil** ——
    ///
    /// `PlayerController.playingSourceInfo` 用它决定要不要显示「缓存中」，
    /// 它读的是索引而不是 `cachedItem`。只给读路径加过期判断的话，
    /// 播放栏会在条目已过期、实际走的是在线流时仍然显示「OPUS 缓存」。
    func meta(for songID: String) -> CacheMeta? {
        guard var meta = index[songID],
              meta.invalidated != true,
              !AudioCacheRetentionPolicy.isExpired(cachedAt: meta.cachedAt, now: now()) else { return nil }
        if format == .aacM4A, meta.measuredOutput != true { meta.bitrateKbps = nil }
        return meta
    }

    var totalCacheBytes: Int64 { index.values.reduce(0) { $0 + $1.sizeBytes } }

    var formattedTotalSize: String {
        totalCacheBytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: totalCacheBytes, countStyle: .file)
    }

    /// 标记正在播放的缓存曲目，淘汰时保护它
    func setCurrentCachedSong(_ songID: String?) {
        currentCachedSongID = songID
    }

    /// 仅对已经从播放器解绑、且确认为坏文件的条目调用。
    func invalidateDamagedItem(for songID: String, url: URL) {
        guard currentCachedSongID != songID, url == fileURL(for: songID), index[songID] != nil else { return }
        if removeCacheFile(at: url) {
            dropIndexEntry(songID)
        } else {
            index[songID]?.invalidated = true
            cachedSongIDs.remove(songID)
        }
        persistIndex()
    }

    // MARK: - 写入

    /// 返回任务标识，播放被打断时可有针对性地取消整曲下载。
    @discardableResult
    func cacheInBackground(songID: String, sourceURL: URL) -> UUID? {
        guard isEnabled, !songID.isEmpty, !sourceURL.isFileURL, currentCachedSongID != songID,
              cachedItem(for: songID) == nil, !cachingSongIDs.contains(songID) else { return nil }
        guard hasSufficientDiskSpace() else {
            CTLog.general.warning("磁盘空间不足，跳过缓存: \(songID)")
            return nil
        }
        let job = PendingCache(songID: songID, sourceURL: sourceURL, generation: clearGeneration)
        cachingSongIDs.insert(songID)
        pendingCaches.append(job)
        pumpCacheQueue()
        return job.id
    }

    private struct PendingCache {
        let id = UUID()
        let songID: String
        let sourceURL: URL
        let generation: Int
    }

    private var pendingCaches: [PendingCache] = []
    private var runningJob: PendingCache?
    private var runningCacheTask: Task<Void, Never>?

    func cancelCacheJob(_ id: UUID) {
        if let index = pendingCaches.firstIndex(where: { $0.id == id }) {
            cachingSongIDs.remove(pendingCaches.remove(at: index).songID)
        } else if runningJob?.id == id {
            runningCacheTask?.cancel()
        }
    }

    private func pumpCacheQueue() {
        guard runningJob == nil, !pendingCaches.isEmpty else { return }
        let job = pendingCaches.removeFirst()
        runningJob = job
        let staged = cacheDirectory.appendingPathComponent("\(Self.tempPrefix)\(job.id).\(format.fileExtension)")
        runningCacheTask = Task(priority: .utility) { [weak self, buildCache] in
            defer {
                try? FileManager.default.removeItem(at: staged)
                self?.finishCacheJob(job)
            }
            do {
                try Task.checkCancellation()
                let result = try await buildCache(job.sourceURL, staged, Self.defaultTargetBitrate)
                try Task.checkCancellation()
                guard let self, job.generation == clearGeneration, currentCachedSongID != job.songID else { return }
                guard result.sizeBytes > 0 else { throw MusicError.invalidResponse }

                let destination = fileURL(for: job.songID)
                // 同目录 rename 原子替换过期文件。取消后的 builder 只可能留下临时文件。
                let resultCode = staged.path.withCString { source in
                    destination.path.withCString { target in rename(source, target) }
                }
                guard resultCode == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let timestamp = now()
                index[job.songID] = CacheMeta(
                    formatName: format.name, bitrateKbps: result.bitrateKbps,
                    sizeBytes: result.sizeBytes, cachedAt: timestamp, lastAccessedAt: timestamp,
                    measuredOutput: true
                )
                persistIndex()
                cachedSongIDs.insert(job.songID)
                purgeExpired()
                trimIfNeeded()
            } catch {
                if !Task.isCancelled {
                    CTLog.general.warning("音频缓存失败 [\(job.songID)]: \(CTLog.sanitize(error.localizedDescription))")
                }
            }
        }
    }

    private func finishCacheJob(_ job: PendingCache) {
        if job.generation == clearGeneration { cachingSongIDs.remove(job.songID) }
        runningJob = nil
        runningCacheTask = nil
        pumpCacheQueue()
    }

    func clearAll() {
        clearGeneration += 1
        // 排队中的任务一并作废：它们本来也会被 clearGeneration 拦下，
        // 但留着会让「缓存中」一直亮着
        pendingCaches.removeAll()
        cachingSongIDs.removeAll()
        // 在途任务也取消：不取消的话它会继续下载+转码整首歌，
        // 完成后才发现代次不匹配，白耗网络、CPU 与临时磁盘
        runningCacheTask?.cancel()
        // 正在播放的缓存文件必须留下：AVPlayer 还挂着它，删掉会让预缓冲窗口失败、
        // 播放中断。保留它的索引项，播放栏也才能继续显示「本地缓存」。
        let protectedID = currentCachedSongID
        let previousIndex = index
        var keptIndex: [String: CacheMeta] = [:]
        if let protectedID, let meta = previousIndex[protectedID] {
            keptIndex[protectedID] = meta
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in Self.cacheClearDeletionTargets(in: files, protecting: protectedID) {
            guard removeCacheFile(at: file) else {
                // 删不掉的（被占用 / 权限）保留索引项：否则它会变成「无索引的
                // 孤儿文件」，下次启动被 refreshIndex 当新文件收养 ——
                // 用户刚点的「清除缓存」在重启后自己长回来，容量也不对。
                // 留着条目，下一轮清理/淘汰还会再试。
                let id = file.deletingPathExtension().lastPathComponent
                if format.contains(file), let meta = previousIndex[id] {
                    keptIndex[id] = meta
                }
                continue
            }
        }
        index = keptIndex
        cachedSongIDs = Set(keptIndex.filter { $0.value.invalidated != true }.keys)
        // 删完再落盘：目标里包含 index.json，先写会被随后的删除抹掉
        persistIndex()
    }

    // MARK: - 私有

    private func fileURL(for songID: String) -> URL {
        cacheDirectory.appendingPathComponent("\(songID).\(format.fileExtension)")
    }

    /// 从索引里剔除一条并调度落盘（文件已确认不存在时用）
    private func dropIndexEntry(_ songID: String) {
        guard index.removeValue(forKey: songID) != nil else { return }
        cachedSongIDs.remove(songID)
        persistIndexSoon()
    }

    /// 删除一个缓存文件。返回文件是否已不存在（删除成功，或本来就没有）。
    ///
    /// 删除失败（文件被占用 / 权限）必须返回 false —— 所有调用点都靠它决定
    /// 是否保留索引项。删不掉却把索引项拿掉的话，文件会变成「孤儿」，
    /// 下次启动被 `refreshIndex` 当新文件收养（`cachedAt` 重置为当时），
    /// 过期条目于是拿到新的 7 天租约、容量统计也跟着失真。
    private func removeCacheFile(at url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // 本来就不在：视作已删除
            return true
        } catch {
            CTLog.general.warning("缓存文件删除失败: \(CTLog.sanitize(error.localizedDescription))")
            return false
        }
    }

    private func indexURL() -> URL {
        cacheDirectory.appendingPathComponent("index.json")
    }

    private func persistIndex() {
        indexFlushTask?.cancel()
        indexFlushTask = nil
        indexDirty = false
        // 写索引失败原先完全静默：下次启动会把所有文件当「索引外的孤儿」重扫一遍，
        // 且没有任何线索。Windows 版为同类失败加了重试与日志，这里至少留下痕迹。
        guard let data = try? JSONEncoder().encode(index) else {
            CTLog.general.warning("缓存索引编码失败，保留盘上旧索引")
            return
        }
        do {
            try data.write(to: indexURL(), options: [.atomic])
        } catch {
            CTLog.general.warning("缓存索引写入失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }

    /// 合并写：转码完成可能连续触发多次，避免每次都全量序列化索引
    private func persistIndexSoon() {
        guard !indexDirty else { return }
        indexDirty = true
        indexFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.persistIndex()
        }
    }

    private func refreshIndex() {
        if let data = try? Data(contentsOf: indexURL()),
           let decoded = try? JSONDecoder().decode([String: CacheMeta].self, from: data) {
            index = decoded
        }
        // 一次列目录，把元数据取齐，避免后续又逐个 stat
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let listing = (try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: keys
        )) ?? []

        // 清扫上次进程被杀留下的临时文件：它们扩展名与正式缓存相同，
        // 原实现会把 tmp-<UUID> 当成正式索引项计入容量
        for file in listing where file.lastPathComponent.hasPrefix(Self.tempPrefix) {
            try? FileManager.default.removeItem(at: file)
        }

        let realFiles = listing.filter(format.contains)
        var present = Set<String>()
        for file in realFiles {
            let id = file.deletingPathExtension().lastPathComponent
            present.insert(id)
            // 索引缺条目但文件在（上次写索引前被杀）：补回来，避免白白重新下载
            if index[id] == nil,
               let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                index[id] = CacheMeta(
                    formatName: format.name, bitrateKbps: nil,
                    sizeBytes: Int64(size),
                    cachedAt: (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now(),
                    lastAccessedAt: nil
                )
            }
        }
        // 文件被系统清理 / 手动删除时同步剔除索引
        index = index.filter { present.contains($0.key) }
        cachedSongIDs = Set(index.filter { $0.value.invalidated != true }.keys)
        // 无条件落盘：筛选后索引可能**变成空的**（系统把缓存文件清光），
        // 而旧条件 `index.isEmpty == false` 恰好在这种时候不写，于是盘上
        // 留下一份指向已不存在文件的过期 index.json。
        persistIndex()
        // 启动时顺手清掉超过保留期的条目。不在这里做的话，
        // 7 天规则只会等到「某首歌转码成功」才触发一次 ——
        // 一个长期不听的 App 可能永远不转码，过期文件就一直堆在盘上。
        purgeExpired()
        // 超过容量的部分也要在启动时收一次：旧版本/手工拷贝可能留下超出
        // 上限的缓存，而容量淘汰原先只在「下一次转码成功」时才发生
        trimIfNeeded()
    }

    /// 清扫超过 `AudioCacheRetentionPolicy.maxAge`（7 天）的条目。
    ///
    /// 与 `trimIfNeeded` 的分工：那个按**容量**淘汰最久未播放的，
    /// 这个按**时间**清掉超龄的。两者都跳过正在播放的文件。
    @discardableResult
    private func purgeExpired() -> Int {
        let expired = AudioCacheRetentionPolicy.expiredIDs(
            cachedAtByID: index.mapValues(\.cachedAt), now: now()
        )
        guard !expired.isEmpty else { return 0 }
        var removed = 0
        for songID in expired {
            // 正在播的先留着：文件删了 AVPlayer 会立刻中断
            guard songID != currentCachedSongID else { continue }
            // 删不掉就保留索引项（原因见 `removeCacheFile`），下一轮再试
            guard removeCacheFile(at: fileURL(for: songID)) else { continue }
            if index.removeValue(forKey: songID) != nil {
                cachedSongIDs.remove(songID)
                removed += 1
            }
        }
        persistIndex()
        if removed > 0 {
            CTLog.general.info("音频缓存过期清理: \(removed) 条超过 \(Int(AudioCacheRetentionPolicy.maxAge / 86400)) 天")
        }
        return removed
    }

    private func touchAccess(songID: String) {
        guard var meta = index[songID] else { return }
        let now = now()
        let last = meta.lastAccessedAt ?? meta.cachedAt
        guard now.timeIntervalSince(last) >= accessTouchInterval else { return }
        meta.lastAccessedAt = now
        index[songID] = meta
        persistIndexSoon()
    }

    private func trimIfNeeded() {
        guard totalCacheBytes > maxCacheBytes else { return }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: keys) else { return }

        // 先把元数据取出来再排序。原先在比较器里逐次 stat()，
        // 500 个文件时比较器被调用约 4500 次 = 4500 次系统调用，且发生在主线程。
        let entries: [(id: String, url: URL, meta: CacheMeta)] = files.compactMap { file in
            guard format.contains(file) else { return nil }
            let id = file.deletingPathExtension().lastPathComponent
            guard let meta = index[id] else { return nil }
            return (id, file, meta)
        }
        // 真正的 LRU：优先淘汰最久未播放的
        let sorted = entries.sorted {
            ($0.meta.lastAccessedAt ?? $0.meta.cachedAt) < ($1.meta.lastAccessedAt ?? $1.meta.cachedAt)
        }

        for entry in sorted {
            // 注意：这里不能再减去一个独立的 freed 累计量 —— totalCacheBytes 是
            // 按 index 实时重算的，removeValue 之后它已经变小了，再减一次会重复扣减，
            // 导致提前 break、缓存仍超上限。
            guard totalCacheBytes > maxCacheBytes else { break }
            // 正在播放的文件不能删：APFS 上已开 fd 可继续读，但预缓冲窗口会失败
            guard entry.id != currentCachedSongID else { continue }
            // 删不掉就保留索引项（原因见 `removeCacheFile`）；总量降不下来时
            // 循环会继续尝试其它条目，不会死循环（迭代有界）
            guard removeCacheFile(at: entry.url) else { continue }
            if index.removeValue(forKey: entry.id) != nil {
                cachedSongIDs.remove(entry.id)
            }
        }
        persistIndex()
    }

    /// 缓存入口的磁盘空间预检（afconvert 对 ENOSPC 只会非 0 退出，错误信息不好读）
    private func hasSufficientDiskSpace() -> Bool {
        let need: Int64 = 64 * 1024 * 1024   // 约 8 分钟无损
        let values = try? cacheDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return true }
        return available > need
    }

    // MARK: - 下载 + 转码（后台执行）

    private nonisolated static func downloadAndTranscode(
        sourceURL: URL, destination: URL, targetBitrate: Int, format: CacheFormat
    ) async throws -> (bitrateKbps: Int?, sizeBytes: Int64) {
        let (download, response) = try await downloadSession.download(from: sourceURL)
        defer { try? FileManager.default.removeItem(at: download) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MusicError.unknown("缓存下载失败")
        }

        let input = destination.deletingLastPathComponent()
            .appendingPathComponent("\(Self.tempPrefix)\(UUID())")
            .appendingPathExtension(try downloadFileExtension(download, mimeType: response.mimeType))
        try FileManager.default.moveItem(at: download, to: input)
        defer { try? FileManager.default.removeItem(at: input) }

        #if os(macOS)
        if format == .opusCAF {
            try await runAfconvert(input: input, output: destination, targetBitrate: targetBitrate)
            return try await measureOutput(destination)
        }
        #endif
        return try await exportM4A(input: input, output: destination)
    }

    /// URLSession 下载的临时文件没有媒体扩展名。优先匹配容器头，兼容无后缀
    /// 或后缀与内容不符的 CDN。媒体格式是否可解码最终由系统转码器判定。
    nonisolated static func downloadFileExtension(_ file: URL, mimeType: String?) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = [UInt8](try handle.read(upToCount: 12) ?? Data())
        if bytes.starts(with: "fLaC".utf8) { return "flac" }
        if bytes.dropFirst(4).starts(with: "ftyp".utf8) { return "m4a" }
        if bytes.starts(with: "caff".utf8) { return "caf" }
        if bytes.starts(with: "OggS".utf8) { return "ogg" }
        if bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WAVE".utf8) { return "wav" }
        switch mimeType {
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/mp4", "audio/m4a", "audio/x-m4a": return "m4a"
        case "audio/aac": return "aac"
        case "audio/mpeg": return "mp3"
        default: break
        }
        if bytes.starts(with: "ID3".utf8) { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xff, bytes[1] & 0xe0 == 0xe0 {
            return bytes[1] & 0xf6 == 0xf0 ? "aac" : "mp3"
        }
        return "audio"
    }

    nonisolated static func exportM4A(input: URL, output: URL) async throws -> (bitrateKbps: Int?, sizeBytes: Int64) {
        let asset = AVURLAsset(url: input)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw MusicError.unknown("无法建立音频缓存")
        }
        if #available(iOS 18, macOS 15, *) {
            try await export.export(to: output, as: .m4a)
        } else {
            export.outputURL = output
            export.outputFileType = .m4a
            await export.export()
            guard export.status == .completed else { throw export.error ?? MusicError.unknown("音频缓存失败") }
        }
        try Task.checkCancellation()
        return try await measureOutput(output)
    }

    private nonisolated static func measureOutput(_ url: URL) async throws -> (bitrateKbps: Int?, sizeBytes: Int64) {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let asset = AVURLAsset(url: url)
        if let bitrate = await PlaybackAudioFormat.inspect(asset)?.bitrateKbps {
            return (bitrate, Int64(size))
        }
        let duration = (try? await asset.load(.duration))?.seconds
        let bitrate = duration.flatMap { $0 > 0 ? PlaybackAudioFormat.kilobitsPerSecond(Double(size) * 8 / $0) : nil }
        return (bitrate, Int64(size))
    }

    /// 下载用专用 session：URLSession.shared 没有资源超时，下载卡死会让「缓存中」永久卡住
    private nonisolated static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 2   // 不要和播放流抢连接池
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

#if os(macOS)
    /// afconvert 超时。超过后强杀，避免 waitUntilExit 永久阻塞导致
    /// continuation 永不 resume、「缓存中」永久显示、utility 线程泄漏。
    private nonisolated static let afconvertTimeout: Duration = .seconds(180)

    /// 调用系统 afconvert：CAF 容器 + OPUS 编码 + 受约束 VBR 128kbps + 48kHz 立体声
    private nonisolated static func runAfconvert(input: URL, output: URL, targetBitrate: Int) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = [
            "-f", "caff",
            "-d", "opus",
            "-s", "2", // 受约束 VBR
            "-b", "\(targetBitrate)",
            "-c", "2",
            "-r", "48000",
            input.path,
            output.path,
        ]

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // 一次性恢复守卫：watchdog 与正常路径可能同时到达，CheckedContinuation 只能 resume 一次
                let resumed = ResumeGuard()

                process.terminationHandler = { proc in
                    guard resumed.claim() else { return }
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: MusicError.unknown("afconvert 转码失败 (\(proc.terminationStatus))"))
                    }
                }

                do {
                    try process.run()
                } catch {
                    if resumed.claim() {
                        continuation.resume(throwing: MusicError.unknown("afconvert 启动失败: \(error.localizedDescription)"))
                    }
                    return
                }

                // watchdog：超时强杀
                Task.detached(priority: .utility) {
                    try? await Task.sleep(for: Self.afconvertTimeout)
                    guard process.isRunning else { return }
                    CTLog.general.warning("afconvert 超时(\(Int(Self.afconvertTimeout.components.seconds))s)，强制终止")
                    process.terminate()
                    // 给 SIGTERM 一点时间，不行就 SIGKILL
                    try? await Task.sleep(for: .seconds(3))
                    if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
    #endif
}

/// 保证 continuation 只被恢复一次（多次 resume 会 crash）
private final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    /// @return true 表示本次调用赢得了恢复权
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

