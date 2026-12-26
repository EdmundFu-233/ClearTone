import Foundation
import AVFoundation
import Combine
import MediaPlayer
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 封面图类型别名。保留这个名字而不是直接写 NSImage：
/// MediaPlayer 的 artwork 回调与 CoverLoader 都用它，语义比具体类型清楚。
#if os(macOS)
typealias PlatformImage = NSImage
#else
typealias PlatformImage = UIImage
#endif

/// 全局唯一播放控制器，管理 AVPlayer、状态、队列、系统媒体集成
@MainActor
public final class PlayerController: ObservableObject {
    public static let shared = PlayerController()

    // MARK: - Published State
    @Published public private(set) var playbackState: PlaybackState = .idle
    @Published public private(set) var duration: TimeInterval = 0
    @Published public var volume: Float = PlaybackVolumePolicy.defaultVolume {
        didSet { applyVolumeToPlayer() }
    }
    @Published public var isMuted: Bool = false {
        didSet { applyVolumeToPlayer() }
    }
    @Published public var queue = PlayQueue()
    @Published public private(set) var currentSong: Song?
    /// 首次加入队列、或删除正在播放的末项后，仍能从队列的选中项开始播放。
    public var canPlayOrResume: Bool { currentSong != nil || !queue.isEmpty }
    /// 最近播放（最新在前，最多 100 首，落盘持久化）
    @Published public private(set) var recentlyPlayed: [Song] = []
    /// 用户设定的全局音质偏好，可能是 `.unknown`（= 跟随账号自动）。
    /// 播放请求用的是下面那个**已解析**的 `requestedQuality`。
    @Published public private(set) var preferredQuality: AudioQuality.QualityLevel = SongQualityPolicy.autoLevel
    /// 实际用于请求的全局音质。偏好为「自动」时按 VIP 解析成具体档位。
    @Published public private(set) var requestedQuality: AudioQuality.QualityLevel = SongQualityPolicy.autoLevel
    /// 当前账号是不是 VIP。只影响「自动」档位的解析，**不改用户显式选择**。
    @Published public private(set) var isAccountVIP = false
    @Published public private(set) var actualQuality: AudioQuality?
    /// 当前播放是否来自本地音频缓存
    @Published public private(set) var isCurrentFromCache = false
    private var isCurrentPreview = false
    /// 单曲音质覆盖（最新在前）。有覆盖的歌一定走网易源，不用本地缓存。
    @Published public private(set) var songQualityOverrides: [SongQualityOverride] = []

    // MARK: - 倍速播放

    /// 当前播放速率。
    ///
    /// 用 `AVPlayer.defaultRate` 而不是每次 `play()` 后改 `rate`：前者会被
    /// `play()` 采纳，一次设置对后续所有 resume/seek 完成路径都生效 ——
    /// 否则每条「恢复播放」的分支都得记得补一句，漏一条就会退回 1.0x。
    @Published public private(set) var playbackRate: Float = 1.0

    /// 可选档位。与网易云/QQ 音乐一致按「常用整数倍」给，而不是连续滑杆 ——
    /// 连续调速在流媒体上会一直触发重新缓冲。
    public static let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// 倍速展示文案，如「1.5×」。
    ///
    /// 刻意不用 `%.2g`：`%.2g` 是**两位有效数字**，1.25 会显示成「1.2×」、
    /// 1.75 会显示成「1.8×」—— 播放的是 1.25x，界面却说 1.2x。
    /// 档位都是 0.25 的整数倍，两位小数去掉多余的 0 就够。
    public static func rateLabel(_ rate: Float) -> String {
        guard abs(rate - 1.0) > 0.01 else { return "1×" }
        var text = String(format: "%.2f", (rate * 100).rounded() / 100)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }

    /// 把持久化的倍速吸附到可选档位。
    ///
    /// 旧队列文件里可能存过 `availableRates` 之外的任意浮点数（界面只给固定档位，
    /// 但更早的版本对写入值没有夹取）。这里必须判断**传入值**是否合法 ——
    /// 原先写的是 `availableRates.contains(playbackRate)`，而 `playbackRate`
    /// 在 `init` 阶段恒为 1.0（一定在档位里），于是 else 分支永远是死代码：
    /// 手改过的 `"playbackRate": 99` 会被原样采纳并再次落盘。
    static func resolveRestoredPlaybackRate(_ value: Float) -> Float {
        if availableRates.contains(value) { return value }
        return availableRates.min(by: { abs($0 - value) < abs($1 - value) }) ?? 1.0
    }

    /// 切换倍速。1.0 视为「正常」，UI 上不显示倍率。
    public func setPlaybackRate(_ rate: Float) {
        let clamped = min(max(rate, 0.25), 3.0)
        guard clamped != playbackRate else { return }
        playbackRate = clamped
        applyRateToPlayer()
        // 写进队列快照：重启后不该把用户的倍速偏好丢掉
        persistState(structureChanged: false)
        updateNowPlayingInfo()
    }

    /// 是否处于非正常倍速（播放栏据此显示倍率徽标）
    public var isRateAdjusted: Bool { abs(playbackRate - 1.0) > 0.01 }

    /// 当前倍速的展示文案；正常速度时为空串。
    public var playbackRateLabel: String {
        isRateAdjusted ? Self.rateLabel(playbackRate) : ""
    }

    /// 把速率落到播放器上。`defaultRate` 对之后的 `play()` 生效；
    /// 已在播放时也要立刻改 `rate`，否则要等到下一次 resume。
    private func applyRateToPlayer() {
        guard let player else { return }
        player.defaultRate = playbackRate
        if playbackState.isPlaying || playbackState.isBuffering {
            player.rate = playbackRate
        }
    }

    // MARK: - 睡眠定时器

    /// 到点后自动暂停。`nil` 表示未设置。
    @Published public private(set) var sleepTimerEndDate: Date?
    private var sleepTimerTask: Task<Void, Never>?

    /// 倒计时由可见的菜单或标签局部刷新，避免每秒使所有播放器观察者失效。
    public var sleepTimerRemaining: TimeInterval {
        max(0, sleepTimerEndDate?.timeIntervalSinceNow ?? 0)
    }

    public func setSleepTimer(minutes: Double) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        let seconds = minutes * 60
        guard seconds.isFinite, seconds > 0, seconds < Double(Int64.max) else {
            sleepTimerEndDate = nil
            return
        }
        let end = Date().addingTimeInterval(seconds)
        sleepTimerEndDate = end
        sleepTimerTask = Task { [weak self] in
            // 最多每分钟校正一次系统时间变化，最后一次直接睡到目标时间。
            while !Task.isCancelled {
                let remaining = end.timeIntervalSinceNow
                guard remaining > 0 else { break }
                do { try await Task.sleep(for: .seconds(min(60, remaining))) }
                catch { return }
            }
            guard !Task.isCancelled, let self, self.sleepTimerEndDate == end else { return }
            self.sleepTimerEndDate = nil
            self.sleepTimerTask = nil
            self.pause()
        }
    }

    public func cancelSleepTimer() {
        setSleepTimer(minutes: 0)
    }

    /// 「此刻在放什么」的可读描述：主信息是实际码率/格式，缓存状态只作次要信息。
    ///
    /// 视图（播放栏 / 全屏播放页 / 迷你播放器窗口）统一从这里取，
    /// 文案规则只在一处（`PlayingSourceFormatter`）定义。
    /// 不是 @Published：与 `actualQuality` / `isCurrentFromCache` 同生命周期，
    /// 它们变化时本属性随之变化，读它的视图本来就会重算。
    public var playingSourceInfo: PlayingSourceInfo? {
        let song = currentSong
        let requested = song.flatMap { $0.source == .netease ? effectiveQuality(for: $0.id) : nil }
        let meta = song.flatMap { audioCache.meta(for: $0.id) }
        return PlayingSourceFormatter.describe(
            actualQuality: actualQuality,
            requestedLevel: requested,
            isFromCache: isCurrentFromCache,
            cacheFormat: meta?.formatName,
            cacheBitrateKbps: meta?.bitrateKbps,
            isCaching: song.map { audioCache.cachingSongIDs.contains($0.id) } ?? false,
            isPreview: isCurrentPreview
        )
    }

    /// 播放进度。
    ///
    /// 刻意**不是** @Published：SwiftUI 对 ObservableObject 只订阅合并后的 objectWillChange，
    /// 没有属性级追踪 —— 任何 @Published 变化都会让所有 @EnvironmentObject 持有者
    /// 的整个 body 重算（PlayerBar / NowPlaying / QueuePanel / MiniPlayer / 侧栏…）。
    /// 高频进度若走 @Published，2Hz 就能把整棵视图树重算一遍。
    /// 视图侧用 `PlaybackTimeObserver` 订阅 `timePublisher` 驱动局部 @State。
    public private(set) var currentTime: TimeInterval = 0

    /// 已缓冲位置。同样不是 @Published：网络抖动时它可达数十 Hz，
    /// 而唯一用途是一个 tooltip，之前的每次更新都是纯浪费的重绘。
    public private(set) var bufferedTime: TimeInterval = 0

    /// 高频时钟：currentTime 每次变化都从这里发出，视图按需订阅。
    /// 播放中 2Hz，拖动时可达 60Hz+，但只影响订阅者，不牵动整棵树。
    public let timePublisher = PassthroughSubject<TimeInterval, Never>()

    // MARK: - Private
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var bufferObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var errorObserver: NSObjectProtocol?
    /// 缓冲中：playbackStalled 通知 + timeControlStatus KVO，两者都在
    /// `detachCurrentItem` 中对称移除
    private var stallObserver: NSObjectProtocol?
    private var timeControlObserver: NSKeyValueObservation?

    private var provider: MusicProvider = NeteaseProvider.shared

    private var currentGeneration: UInt = 0
    private var recovery = PlaybackRecovery()
    private var recoveryError: MusicError?
    private var retryTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var networkMonitor: PlaybackNetworkMonitor?
    private var networkOnline: Bool?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let inspectAudio: @MainActor @Sendable (AVAsset, AVAssetTrack?) async -> PlaybackAudioFormat.Metadata?
    private let injectedAudioCache: AudioCacheManager?
    private var audioCache: AudioCacheManager { injectedAudioCache ?? .shared }
    private var probeTask: Task<Void, Never>?
    private(set) var sourceURL: URL?
    private var cacheCandidate: URL?
    private var cacheJob: UUID?
    private var attemptedCacheDownload = false
    private var bypassAudioCache = false
    private var lastPlaybackPosition: TimeInterval = 0
    private var cachePlaybackStart: TimeInterval?
    private var itemReady = false
    private var restoringPosition = false
    private var seekTask: Task<Void, Never>?
    /// 单调递增的 seek 令牌。已提交给 AVFoundation 的 seek 无法撤销，
    /// 只能靠它让过期回调自行放弃写回。
    private var seekToken: UInt64 = 0
    /// 封面下载任务，切歌时取消，避免旧封面白跑一遍网络
    private var artworkTask: Task<Void, Never>?
    /// 缓冲位置的节流发布时间
    private var lastBufferPublishAt = Date.distantPast
    /// 记录一个 target，deinit 时统一回收
    private func keepRemoteTarget(_ command: MPRemoteCommand, _ token: Any) {
        remoteCommandBox.add(command: command, token: token)
    }
    private var isUserSeeking = false
    private var loadTask: Task<Void, Never>?
    /// 取址在途时播放器可能尚未创建，单独记录以便暂停和恢复共享这一请求。
    private var isLoadInFlight = false
    private var pendingRestoreTime: TimeInterval?
    private var pendingAutoplay = false
    private var lastProgressSaveAt = Date.distantPast
    private let progressSaveInterval: TimeInterval = 5

    /// 单曲音质覆盖的持久化 key 与容量上限
    private static let songQualityOverridesKey = "songQualityOverrides"
    private static let maxSongQualityOverrides = 200

    init(
        audioCache: AudioCacheManager? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        inspectAudio: @escaping @MainActor @Sendable (AVAsset, AVAssetTrack?) async -> PlaybackAudioFormat.Metadata? = {
            await PlaybackAudioFormat.inspect($0, track: $1)
        },
        connectToSystem: Bool = true
    ) {
        injectedAudioCache = audioCache
        self.sleep = sleep
        self.inspectAudio = inspectAudio
        guard connectToSystem else { return }
        networkMonitor = PlaybackNetworkMonitor { [weak self] online in
            self?.networkChanged(online: online)
        }
        setupRemoteCommands()
        #if os(iOS)
        setupAudioSessionNotifications()
        #endif
        recentlyPlayed = PersistenceStore.shared.loadRecentSongs()
        songQualityOverrides = loadSongQualityOverrides()
        // 设置页的音质是权威值：队列文件里的可能落后（例如先改设置、还没播放过）。
        //
        // 语义上要分清两件事：`loadPersistedState` 往 `requestedQuality` 里塞的
        // 是**已解析**的档位（无偏好含义），而 `AppSettings.preferredQuality`
        // 是**偏好**（可能是「自动」）。所以权威值取自设置，且要重新解析一次；
        // 队列里那个值在下面被直接覆盖，不作为偏好的来源 ——
        // 拿它当偏好会把「上次因为是 VIP 才解析成无损」冻成永久显式选择。
        let settings = PersistenceStore.shared.loadSetting(forKey: "appSettings", as: AppSettings.self)
        // 启动**只恢复 UI 状态，不拉流**（与 Windows 版对齐）：
        // 原先这里会 startRestoredPlayback(autoplay:false) → beginPlay，
        // 于是每次启动都发一次拉流请求、把 item 挂上并开始缓冲，甚至触发
        // 整首缓存下载 —— 用户只是打开窗口就被消耗了流量、解码器与内存。
        // 现在点播放时 `resume()` 会走 `player == nil` 分支重建播放源并按需恢复进度。
        loadPersistedState(restorePosition: settings?.resumePlaybackOnLaunch == true)
        preferredQuality = settings?.preferredQuality ?? SongQualityPolicy.autoLevel
        requestedQuality = SongQualityPolicy.effectiveGlobalLevel(
            preference: preferredQuality, isVIP: isAccountVIP
        )
        // 系统媒体中心仍立即显示恢复的曲目（暂停态）。只写元数据、不加载封面：
        // 启动路径保持零网络请求，封面在首次播放时才补上。
        if currentSong != nil {
            updateNowPlayingInfo(loadArtwork: false)
        }
    }

    /// (所属 command, target token) 的容器。
    /// Swift 6 下 `deinit` 是 nonisolated 的，不能直接访问 PlayerController 的隔离存储，
    /// 所以放进一个独立的不可变快照盒子里。
    private let remoteCommandBox = RemoteCommandBox()

    deinit {
        // 单例下 init 只跑一次，但重建实例时若不摘掉 target，
        // 同一个按键会触发 N 次（音量跳变、连播 N 首）。
        // removeTarget 定义在 MPRemoteCommand 上，所以要连同所属 command 一起保存。
        remoteCommandBox.removeAllTargets()
    }

    // MARK: - 公共配置

    public func setProvider(_ provider: MusicProvider) {
        self.provider = provider
    }

    // MARK: - 播放控制

    public func play(songs: [Song], startAt index: Int = 0) {
        guard !songs.isEmpty else {
            // 空列表：停止当前播放并清空队列，避免“旧歌继续响 + 队列为空”的状态不一致
            clearQueue()
            return
        }
        queue.replace(with: ManagedLocalFileResolver.resolve(songs), startAt: index)
        playCurrent()
    }

    public func playCurrent() {
        guard let item = queue.currentItem else { return }
        play(song: item.song)
    }

    public func play(song: Song) {
        let song = ManagedLocalFileResolver.resolve(song)
        resetRecovery()
        recordHistory(song)
        beginPlay(song, restoreTime: nil, autoplay: true)
    }

    private func recordHistory(_ song: Song) {
        var history = recentlyPlayed.filter { $0.id != song.id }
        history.insert(song, at: 0)
        if history.count > 100 { history = Array(history.prefix(100)) }
        recentlyPlayed = history
        // 编码 + 落盘挪到后台：100 首 Song 的 JSON 编码在主线程是可见的尖峰，
        // 且切歌瞬间会与 persistState 叠加
        Task { await PersistenceStore.PersistenceWriter.shared.schedule(recentSongs: history) }
    }

    private func beginPlay(_ song: Song, restoreTime: TimeInterval?, autoplay: Bool, refreshURL: Bool = false) {
        #if os(iOS)
        interruptionShouldResume = false
        #endif
        currentGeneration &+= 1
        let generation = currentGeneration
        cancelRecoveryWork()
        loadTask?.cancel()
        loadTask = nil
        isCurrentPreview = false
        actualQuality = nil
        isCurrentFromCache = false
        // 切歌一开始就停掉旧播放器：解除 item + 暂停，旧歌曲的时间观察者
        // 随 detachCurrentItem 一起摘掉，A 的时钟不会继续写进 B 的进度。
        // 只 detach 不 teardownPlayer —— AVPlayer 实例必须跨曲复用（见
        // detachCurrentItem 的说明）：每次换歌重建会重新协商解码器与输出路由，
        // 切歌处会出现中断、延迟与 CPU 尖峰。startPlayback 会在需要时新建实例。
        detachCurrentItem()
        // 先撤销「正在播放的缓存曲目」保护：`loadAndPlay` 只有命中缓存才会重新登记。
        // 否则从缓存歌切到在线歌后，上一首的缓存文件会被永久保护 —— 既不会过期
        // 也不会被 LRU 淘汰，等于永久占着容量名额。
        audioCache.setCurrentCachedSong(nil)

        // 「不自动出声」的一路（重启恢复、暂停中切音质）状态直接给 .paused：
        // 拉流窗口里用户看到的必须是「▶ 播放」而不是「⏸ 暂停」——
        // 播放按钮的图标由 isPlayIntentActive 决定，.loading 恒为 true，
        // 若这里给 .loading，按钮会显示成暂停、点下去却是「开始播放」，
        // 语义正好反过来（见 togglePlayPause 的 .loading 分支）。
        playbackState = autoplay ? .loading(songID: song.id) : .paused(songID: song.id)
        currentSong = song
        duration = song.duration
        currentTime = restoreTime ?? 0
        timePublisher.send(currentTime)
        lastPlaybackPosition = currentTime
        bufferedTime = 0
        pendingRestoreTime = restoreTime
        pendingAutoplay = autoplay

        // 立刻把新歌写进系统媒体中心（暂停态，封面后台加载）。
        // 原先只在 item readyToPlay 后才更新 —— 加载慢时锁屏/控制中心一直显示
        // 上一首；加载失败则永远不会更新。与 Windows 版「切歌即刷新元数据」对齐。
        updateNowPlayingInfo()

        persistState(structureChanged: true)
        #if os(iOS)
        if autoplay {
            do { try activateAudioSession() } catch {
                isLoadInFlight = false
                handlePlayError(MusicError.unknown("音频会话暂时无法启动，请恢复播放"), for: song)
                return
            }
        }
        #endif
        isLoadInFlight = true
        loadTask = Task { await loadAndPlay(song: song, generation: generation, refreshURL: refreshURL) }
    }

    private func loadAndPlay(song: Song, generation: UInt, refreshURL: Bool) async {
        guard !Task.isCancelled, generation == currentGeneration else { return }
        do {
            let playable: PlayableURL
            var shouldCache = false
            switch song.source {
            case .local:
                guard let url = song.localFileURL, FileManager.default.fileExists(atPath: url.path) else {
                    throw MusicError.fileNotFound
                }
                playable = PlayableURL(url: url, quality: AudioQuality(level: .unknown, isActual: true))
            case .netease:
                // 单曲音质覆盖优先于全局设置；有覆盖就一定走网易源（跳过本地缓存），
                // 否则默认吃缓存（128kbps OPUS，秒开）
                let override = qualityOverride(for: song.id)
                let level = SongQualityPolicy.effectiveLevel(override: override, global: requestedQuality)
                if !bypassAudioCache, SongQualityPolicy.useLocalCache(hasOverride: override != nil),
                   let cached = audioCache.cachedItem(for: song.id) {
                    // 登记「正在播放的缓存曲目」：`AudioCacheManager.trimIfNeeded`
                    // 会跳过它，否则可能删掉 AVPlayer 正在读的文件。
                    // 原先 `setCurrentCachedSong` 全工程零调用方，那条保护形同虚设。
                    audioCache.setCurrentCachedSong(song.id)
                    playable = PlayableURL(
                        url: cached.url,
                        quality: AudioQuality(level: .unknown, bitrate: cached.bitrateKbps,
                                              isActual: true),
                        isCached: true
                    )
                } else {
                    guard networkOnline != false else {
                        throw bypassAudioCache ? MusicError.damagedAudioCache : MusicError.networkUnavailable
                    }
                    var remote = try await provider.fetchPlayableURL(songID: song.id, quality: level, forceRefresh: refreshURL)
                    // 无损（FLAC）接口常把 br 报成 0，用 size×8/时长 反算真实平均码率，
                    // 否则播放栏只能显示「无损」而看不出实际拿到了多少
                    if remote.quality.bitrate == nil {
                        remote.quality.bitrate = SongQualityPolicy.derivedBitrateKbps(
                            sizeBytes: remote.sizeBytes, duration: song.duration
                        )
                    }
                    playable = remote
                    shouldCache = SongQualityPolicy.shouldWriteCache(hasOverride: override != nil, isPreview: remote.isPreview)
                }
            }

            // 已切换歌曲或播放已停止：在途 URL 响应作废，不得再改状态/重建播放器
            guard !Task.isCancelled, generation == currentGeneration, playbackState.songID == song.id else { return }

            // 拉流结束。item 刚接上、还没 readyToPlay，状态仍是 .loading，
            // 那段时间由 `playbackState.isLoading` 继续表示「还在准备」
            isLoadInFlight = false
            isCurrentPreview = playable.isPreview
            actualQuality = playable.quality
            isCurrentFromCache = playable.isCached
            CTLog.playback.info("播放源: \(playable.isCached ? "缓存" : "在线", privacy: .public) id=\(song.id, privacy: .public) 质量=\(playable.quality.level.rawValue, privacy: .public)")
            startPlayback(playable: playable, shouldCache: shouldCache, song: song, generation: generation)
        } catch {
            // 只有仍属于当前代次的那次拉流才配改动这个标志
            if generation == currentGeneration { isLoadInFlight = false }
            guard generation == currentGeneration else { return }
            handlePlayError(error, for: song)
        }
    }

    private func applyVolumeToPlayer() {
        let output = PlaybackVolumePolicy.output(volume: volume, isMuted: isMuted)
        player?.volume = output.volume
        player?.isMuted = output.isMuted
    }

    private func startPlayback(playable: PlayableURL, shouldCache: Bool, song: Song, generation: UInt) {
        let url = playable.url
        sourceURL = url
        cacheCandidate = shouldCache && !url.isFileURL ? url : nil

        // 顺序至关重要：**先确保播放器存在，再挂齐所有观察者，最后才把 item 交进去。**
        // 反过来（先 replaceCurrentItem 再挂 KVO）会丢事件：复用一个已热起来的
        // AVPlayer 时，replaceCurrentItem 会立刻开始加载，本地文件或热连接下
        // item 可能在 KVO 挂上之前就变成 .readyToPlay，于是 readyToPlay 回调
        // 永远不会送达，startAudio 不执行、player.play() 从不调用 —— 表现就是没声音。
        if player == nil {
            player = AVPlayer()
        }
        applyVolumeToPlayer()

        let item = AVPlayerItem(url: url)
        // 倍速时保持音调。不设的话 1.5x 会变成「花栗鼠」，
        // 而这是变速播放最容易被用户当成 bug 的一环。
        // .timeDomain 是变调算法里最快的一种，流媒体上延迟最小；
        // .spectral 音质更好但 CPU 开销大，远程流上容易掉帧。
        item.audioTimePitchAlgorithm = .timeDomain
        playerItem = item

        // 状态监听
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self = self, generation == self.currentGeneration else { return }
                self.handleItemStatus(item, song: song, generation: generation)
            }
        }

        // 缓冲监听。loadedTimeRanges 在网络抖动时可达数十 Hz，
        // 这里做 1 秒节流：唯一消费方是一个 tooltip，不需要那么精确。
        bufferObserver = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self = self, generation == self.currentGeneration else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastBufferPublishAt) >= 1 else { return }
                self.lastBufferPublishAt = now
                if let range = item.loadedTimeRanges.first?.timeRangeValue {
                    self.bufferedTime = range.start.seconds + range.duration.seconds
                }
            }
        }

        // 播放结束
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.currentGeneration,
                      self.pendingAutoplay, self.recoveryError == nil else { return }
                self.playbackState = .ended(songID: song.id)
                self.handleTrackEnded()
            }
        }

        // 播放失败
        errorObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] notification in
            let nsError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor in
                guard let self = self, generation == self.currentGeneration else { return }
                guard let item = self.playerItem else { return }
                self.handlePlayError(self.classifyItemError((nsError as Error?) ?? item.error, item: item), for: song)
            }
        }

        // 缓冲中检测。原先 PlaybackState.buffering 是纯死设计（声明后零赋值），
        // 网络抖动时界面没有任何缓冲提示。
        // playbackStalled 覆盖「已经开始播放又卡住」，timeControlStatus 覆盖「首次缓冲」。
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, generation == self.currentGeneration else { return }
                self.playbackBeganWaiting()
            }
        }
        timeControlObserver = player?.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self = self, generation == self.currentGeneration else { return }
                switch player.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    self.playbackBeganWaiting()
                case .playing:
                    // 缓冲结束：恢复为 playing（endOfMedia 由 endedObserver 负责）
                    if self.pendingAutoplay, self.recoveryError == nil,
                       self.playbackState.isBuffering, let songID = self.playbackState.songID {
                        self.playbackState = .playing(songID: songID)
                        self.updateNowPlayingPlaybackState()
                    }
                default:
                    break
                }
            }
        }

        // 时间监听
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                // 校验代次：旧歌曲的时钟不得写入新歌曲或已停止的播放器
                guard let self = self, generation == self.currentGeneration,
                      !self.restoringPosition, self.pendingAutoplay, self.recoveryError == nil,
                      self.itemReady else { return }
                let seconds = time.seconds
                // 时长异常的流会给 NaN/Inf。NaN 灌进 currentTime 之后，
                // 每一份持久化快照都会编码失败（整份被 try? 吞掉），
                // 表现是「设置和队列从此再也存不上」。
                guard seconds.isFinite, seconds >= 0 else { return }
                let advanced = seconds > self.lastPlaybackPosition + 0.01
                if advanced, self.player?.timeControlStatus == .playing { self.cancelStallWatch() }
                guard !self.isUserSeeking else { return }
                self.lastPlaybackPosition = seconds
                self.currentTime = seconds
                self.timePublisher.send(seconds)
                if advanced, self.player?.timeControlStatus == .playing {
                    self.enqueueCacheIfReady(at: seconds, generation: generation)
                }
                // 不在这里调 updateNowPlayingElapsedTime()：写 nowPlayingInfo 字典会触发
                // COW + 序列化 + 到 mediaremote 的 XPC，2Hz 持续唤醒。系统会根据
                // PlaybackRate 自行外推，只在 seek 完成后同步一次即可。
                self.persistProgressThrottled()
            }
        }

        // 观察者全部挂好，现在才把 item 交给播放器开始加载
        player?.replaceCurrentItem(with: item)

        // 兜底：挂观察者的瞬间 item 可能已经是 ready（极快的本地文件 / 热连接）。
        // KVO 不会补发历史值，所以这里同步检查一次，避免漏掉 readyToPlay。
        handleItemStatus(item, song: song, generation: generation)
        if !itemReady, !url.isFileURL { startStallWatch() }
    }

    private func handleItemStatus(_ item: AVPlayerItem, song: Song, generation: UInt) {
        guard generation == currentGeneration, playerItem === item, recoveryError == nil else { return }
        switch item.status {
        case .readyToPlay:
            guard !itemReady else { return }
            itemReady = true
            probeAudioFormat(for: item, generation: generation)
            startAudio(generation: generation, songID: song.id)
        case .failed:
            handlePlayError(classifyItemError(item.error, item: item), for: song)
        default:
            break
        }
    }

    private func classifyItemError(_ error: Error?, item: AVPlayerItem) -> MusicError {
        let isRemote = sourceURL?.isFileURL == false
        #if os(iOS)
        let canDiagnoseCache = isCurrentFromCache && !audioSessionInterrupted
        #else
        let canDiagnoseCache = isCurrentFromCache
        #endif
        let status = isRemote ? item.errorLog()?.events.last?.errorStatusCode : nil
        return PlaybackItemError.classify(
            error, isCache: canDiagnoseCache,
            isRemote: isRemote, httpStatus: status
        )
    }

    private func probeAudioFormat(for item: AVPlayerItem, generation: UInt) {
        let asset = item.asset
        let track = item.tracks.first { $0.isEnabled && $0.assetTrack?.mediaType == .audio }?.assetTrack
        probeTask = Task { [weak self, weak item, inspectAudio] in
            let metadata = await inspectAudio(asset, track)
            guard let self, !Task.isCancelled, generation == currentGeneration, let item, playerItem === item,
                  var quality = actualQuality else { return }
            quality.codec = metadata?.codec ?? quality.codec
            quality.sampleRate = metadata?.sampleRate ?? quality.sampleRate
            quality.bitDepth = metadata?.bitDepth ?? quality.bitDepth
            quality.bitrate = metadata?.bitrateKbps ?? quality.bitrate
            actualQuality = quality
        }
    }

    /// 可播放后按恢复意图启动音频（含恢复进度 seek）
    private func startAudio(generation: UInt, songID: String) {
        guard let player = player else { return }

        // 用 AVPlayerItem 的实际时长校正 duration：只信 API 元数据时，
        // 本地文件或某些 CDN 转码流会出现「拖到 99% 就结束 / 提前结束」
        if let item = playerItem {
            let actual = item.duration.seconds
            if actual.isFinite, actual > 1, abs(actual - self.duration) > 0.5 {
                CTLog.playback.info("时长校正: \(Int(self.duration))s → \(Int(actual))s")
                self.duration = actual
            }
        }

        let restoreTime = pendingRestoreTime
        pendingRestoreTime = nil
        if let restoreTime, restoreTime > 0 {
            let target = duration > 0 ? min(restoreTime, max(0, duration - 0.1)) : restoreTime
            restoringPosition = true
            let token = seekToken
            let cmTime = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                Task { @MainActor in
                    guard generation == self.currentGeneration, self.recoveryError == nil else { return }
                    self.restoringPosition = false
                    if token == self.seekToken {
                        guard finished else {
                            if let song = self.currentSong, let item = self.playerItem {
                                let failure = item.error.map { self.classifyItemError($0, item: item) }
                                    ?? (self.sourceURL?.isFileURL == false ? .playbackStalled : .unknown("无法恢复原播放进度"))
                                self.handlePlayError(failure, for: song)
                            }
                            return
                        }
                        self.lastPlaybackPosition = target
                        self.currentTime = target
                        self.timePublisher.send(target)
                    }
                    if self.pendingAutoplay {
                        self.player?.defaultRate = self.playbackRate
                        self.player?.play()
                        self.playbackState = .playing(songID: songID)
                    }
                    self.updateNowPlayingInfo()
                }
            }
        } else {
            if pendingAutoplay {
                player.defaultRate = playbackRate
                player.play()
            }
            playbackState = pendingAutoplay
                ? .playing(songID: songID)
                : .paused(songID: songID)
            updateNowPlayingInfo()
        }
    }

    public func pause() {
        #if os(iOS)
        interruptionShouldResume = false
        #endif
        pendingAutoplay = false
        cancelCacheDownload(allowRetry: true)
        cancelRecoveryWork()
        player?.pause()
        // 保留失败原因与重建标记，下一次恢复从同曲重新取源。
        if case .failed = playbackState {
            updateNowPlayingPlaybackState()
            return
        }
        if let songID = playbackState.songID {
            playbackState = .paused(songID: songID)
        }
        if currentSong != nil {
            persistState(structureChanged: false)
        }
        updateNowPlayingPlaybackState()
    }

    public func resume() {
        guard canPlayOrResume else { return }
        #if os(iOS)
        do {
            try activateAudioSession()
        } catch {
            // 会话激活失败是**暂时性**的：中断还没结束、别的 App 正占着会话、
            // 或者耳机刚拔掉。早先这里把 playbackState 打成 .failed ——
            // 一旦 latch，界面就停在错误态，队列、进度、重试按钮全都跟着废，
            // 而真正该做的只是过一会儿再试一次。
            // 现在保持原状态：用户再点播放就会重新激活。
            CTLog.playback.error("恢复播放时音频会话激活失败: \(CTLog.sanitize(error.localizedDescription))")
            return
        }
        #endif
        if recoveryError != nil {
            recovery = PlaybackRecovery()
            retryCurrentSource()
            return
        }
        // 播放源还在准备中（URL 在途，或 item 已挂上但还没 readyToPlay）：
        // 只把意图翻成播放，**不重新拉流** —— 走 beginPlay 会递增代次、取消正在途的
        // 请求并从头再来一遍（用户会听到重新加载，进度也可能被重置）。
        // 真正出声由 startAudio 在 ready 之后按最新意图决定。
        if isPreparingPlayback {
            pendingAutoplay = true
            if let songID = playbackState.songID {
                // 现在确实有一场播放在进行（只是还没准备好）：显示「加载中 + 暂停图标」，
                // 等 startAudio 落到 .playing；按钮语义与图标这才一致
                playbackState = .loading(songID: songID)
            }
            if sourceURL?.isFileURL == false { startStallWatch() }
            updateNowPlayingPlaybackState()
            return
        }
        // 队列里还有歌、却没有「当前歌曲」（典型：删掉了正在播放的最后一首，
        // stopPlayback 清空了 currentSong 而队列非空）：从队列当前条目接着放。
        // 否则播放键会变成死键 —— player / currentSong 都是 nil，点下去毫无反应。
        if currentSong == nil {
            if queue.currentItem != nil {
                playCurrent()
            } else if let first = queue.items.first {
                _ = queue.jumpTo(itemID: first.id)
                playCurrent()
            }
            return
        }
        if playerItem == nil {
            // 播放器尚未建立（如重启后从持久化恢复）：重建播放并按用户意图恢复进度
            beginRestoredPlayback(autoplay: true)
            return
        }
        // 播完的曲目（顺序播放最后一首结束 / 手动 stop 后仍在队列）：从头重放
        if let song = currentSong, duration > 0, currentTime >= max(duration - 0.5, 0) {
            resetRecovery()
            beginPlay(song, restoreTime: nil, autoplay: true)
            return
        }
        pendingAutoplay = true
        // defaultRate 必须在 play() 之前设好：play() 会把它当作起始速率
        player?.defaultRate = playbackRate
        player?.play()
        if sourceURL?.isFileURL == false { startStallWatch() }
        // 不能取 `playbackState.songID`：队列播完后状态是 `.idle`，用户拖回去再点播放时
        // 它是 nil，声音出来了界面却还显示「播放」，切换键也暂停不了。
        if let song = currentSong {
            playbackState = .playing(songID: song.id)
        }
        updateNowPlayingPlaybackState()
    }

    /// 取址、准备音轨和恢复位置期间，由各自的完成回调读取最新播放意图。
    private var isPreparingPlayback: Bool {
        guard currentSong != nil else { return false }
        return isLoadInFlight || (playerItem != nil && !itemReady) || restoringPosition
    }

    /// 从持久化状态重建播放（重启后首次点播放时调用），恢复保存的进度
    private func beginRestoredPlayback(autoplay: Bool) {
        guard let song = currentSong, playerItem == nil else { return }
        if autoplay, recentlyPlayed.first?.id != song.id { recordHistory(song) }
        beginPlay(song, restoreTime: currentTime > 0 ? currentTime : nil, autoplay: autoplay)
    }

    public func togglePlayPause() {
        switch playbackState {
        case .playing, .buffering: pause()
        case .loading:
            // 加载中按钮显示的是「⏸ 暂停」（loading 也算 play intent），点它必须真的有反应。
            // 原先这里是 `break`：图标摆着暂停、点下去毫无动静。
            // 按当前意图决定往哪边翻，ready 之后由 startAudio 采纳最新意图。
            if pendingAutoplay { pause() } else { resume() }
        case .paused, .idle, .ended, .failed: resume()
        }
    }

    public func next() {
        guard let item = queue.next() else { return }
        play(song: item.song)
    }

    /// The previous command can restart the current item even at the first queue position.
    var canRestartCurrentSong: Bool {
        switch playbackState {
        case .idle, .failed, .ended: false
        default: player?.currentItem != nil && currentTime > 3
        }
    }

    /// 所有“上一首”入口共用的能力判定：既能回退队列，也能重开当前首曲。
    var canGoPrevious: Bool { queue.hasPrevious || canRestartCurrentSong }

    public func previous() {
        if canRestartCurrentSong {
            seek(to: 0)
            return
        }
        guard let item = queue.previous() else { return }
        play(song: item.song)
    }

    /// 拖动过程中的预览：只更新 UI 时间，不提交 seek。
    ///
    /// 原实现在 Slider 的每帧（60~120Hz）都提交一次零容差精确 seek。
    /// `.zero` 容差意味着不能用关键帧近似，必须从邻近关键帧重新解码；
    /// 而 `Task.cancel()` 撤不回已提交给 AVFoundation 的 seek，
    /// 于是拖动过程中会累积 N 个已执行请求 —— 音频断续、耗电飙升，
    /// 最终 currentTime 取决于哪个 completion 最后返回。
    public func previewSeek(to time: TimeInterval) {
        // NaN/±Inf 不得进入状态：进度条的区间上界取自 `max(duration, 1)`，
        // 而 Swift 的 `max(NaN, 1)` 返回 NaN —— 拖出来的就是 NaN。
        // 它一旦写进 currentTime，持久化快照会整份编码失败。
        guard let time = seekTarget(time) else { return }
        isUserSeeking = true
        currentTime = time
        timePublisher.send(time)
    }

    /// 拖动结束：提交一次精确 seek
    public func commitSeek(to time: TimeInterval) {
        guard let time = seekTarget(time) else { return }
        isUserSeeking = true
        currentTime = time
        timePublisher.send(time)
        // 单调递增的令牌替代 Task.cancel()：已提交的 seek 无法撤销，
        // 只能让旧回调自己发现"我不是最新的"而放弃写回
        seekToken &+= 1
        let token = seekToken
        let generation = currentGeneration
        seekTask?.cancel()
        // 取址中、等待 item 就绪、暂停恢复和失败重试时，播放器尚不能 seek。
        // 记录最后一次提交的位置，交给 startAudio 或下一次重建播放源时使用。
        // 这里也不能取消首次缓冲的超时监测。
        guard itemReady, playerItem != nil else {
            isUserSeeking = false
            pendingRestoreTime = time
            lastPlaybackPosition = time
            updateNowPlayingElapsedTime()
            persistState()
            return
        }
        cancelStallWatch()
        cancelCacheDownload(allowRetry: true)
        seekTask = Task { [weak self] in
            guard let self else { return }
            // 必须在**提交 seek 之前**就放弃：`Task.cancel()` 撤不回已交给
            // AVFoundation 的 seek。换歌（beginPlay 会 cancel seekTask 但会递增
            // generation）后旧任务若还执行，会把新歌 seek 到旧歌的位置。
            guard !Task.isCancelled, token == self.seekToken,
                  generation == self.currentGeneration else { return }
            let cmTime = CMTime(seconds: time, preferredTimescale: 600)
            let finished = await self.player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard token == self.seekToken, generation == self.currentGeneration, !Task.isCancelled else { return }
            self.isUserSeeking = false
            if finished == true {
                self.lastPlaybackPosition = time
            } else {
                self.currentTime = self.lastPlaybackPosition
                self.timePublisher.send(self.currentTime)
            }
            if self.sourceURL?.isFileURL == false { self.startStallWatch() }
            self.updateNowPlayingElapsedTime()
            if self.currentSong != nil {
                self.persistState(structureChanged: false)
            }
        }
    }

    private func seekTarget(_ time: TimeInterval) -> TimeInterval? {
        guard currentSong != nil, time.isFinite else { return nil }
        let target = max(0, time)
        if duration.isFinite, duration > 0 { return min(duration, target) }
        return target < Double(Int64.max) / 600 ? target : nil
    }

    /// 保留旧接口：内部按"预览 + 立即提交"处理，供键盘/菜单等一次性跳转使用
    public func seek(to time: TimeInterval) {
        commitSeek(to: time)
    }

    public func setPlayMode(_ mode: PlayMode) {
        queue.mode = mode
        persistState(structureChanged: true)
    }

    /// 顺序播放 → 列表循环 → 单曲循环 → 随机，按播放栏按钮的同一顺序轮转
    public func cyclePlayMode() {
        let next: PlayMode
        switch queue.mode {
        case .sequential: next = .loopAll
        case .loopAll: next = .loopOne
        case .loopOne: next = .shuffle
        case .shuffle: next = .sequential
        }
        setPlayMode(next)
    }

    /// 相对当前进度跳转。菜单/键盘的 ±15 秒。
    public func seek(by seconds: TimeInterval) {
        commitSeek(to: currentTime + seconds)
    }

    // MARK: - 队列操作

    public func appendToQueue(_ song: Song) {
        queue.append(song)
        persistState(structureChanged: true)
    }

    public func insertNext(_ song: Song) {
        queue.insertNext(song)
        persistState(structureChanged: true)
    }

    public func removeFromQueue(itemID: UUID) {
        let wasCurrent = currentSong != nil && queue.currentItem?.id == itemID
        // 删的是「正在播放且已是最后一首」：后面没有可接的歌，应当停止。
        // `PlayQueue.remove` 在删掉末项后会把 currentIndex 回夹到 `count - 1`，
        // 于是 `queue.currentItem` 变成**上一首**，照原逻辑会倒着播回去。
        let removedLastCurrent = wasCurrent && queue.currentIndex == queue.items.count - 1
        guard queue.remove(itemID: itemID) else { return }
        // 删除的是正在播放的条目：立即同步到新的当前歌曲，避免结束回调再推进一次导致跳歌
        guard wasCurrent else {
            persistState(structureChanged: true)
            return
        }
        if removedLastCurrent {
            stopPlayback()
        } else if let next = queue.currentItem {
            if playbackState.isPlayIntentActive {
                play(song: next.song)
            } else {
                // 编辑队列不改变暂停意图，也不为下一首提前取址、下载或写播放历史。
                stopPlayback(selecting: next.song)
            }
        } else {
            stopPlayback()
        }
    }

    /// 确认框打开期间队列可能被替换。按条目 UUID 校验，不能只比较歌曲或数量。
    func clearQueue(ifMatching snapshot: [QueueItem]) {
        guard !snapshot.isEmpty, queue.items == snapshot else { return }
        clearQueue()
    }

    public func clearQueue() {
        queue.clear()
        stopPlayback()
    }

    /// 批量追加到队列末尾。
    ///
    /// 逐首调用 `appendToQueue` 会为每首歌各触发一次持久化写入：
    /// 1000 首的歌单点「添加到队列」就是 1000 次 JSON 编码 + 落盘。
    /// 批量接口只写一次。
    public func appendToQueue(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        queue.append(contentsOf: songs)
        persistState(structureChanged: true)
    }

    /// 批量插到当前歌曲之后（保持传入顺序）。
    ///
    /// 非空队列：`PlayQueue.insertNext` 每首固定插在 `currentIndex + 1`，
    /// 正序遍历会把整批插成倒序，所以倒序插入。
    /// 空队列：首次 `insertNext` 是 append（currentIndex 变 0），之后再插会插到
    /// 索引 1（已插入项之前）—— 倒序遍历在这里反而会插反，必须直接 append。
    public func insertNext(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        if queue.currentIndex < 0 {
            queue.append(contentsOf: songs)
        } else {
            for song in songs.reversed() {
                queue.insertNext(song)
            }
        }
        persistState(structureChanged: true)
    }

    public func moveQueueItems(fromOffsets: IndexSet, toOffset: Int) {
        queue.move(fromOffsets: fromOffsets, toOffset: toOffset)
        persistState(structureChanged: true)
    }

    public func jumpTo(itemID: UUID) {
        if queue.jumpTo(itemID: itemID), let item = queue.currentItem {
            play(song: item.song)
        }
    }

    // MARK: - 音质

    /// 统一音质入口：设置页修改后同步到播放器，并让之后的播放请求使用新音质
    public func setRequestedQuality(_ level: AudioQuality.QualityLevel) {
        let resolved = SongQualityPolicy.effectiveGlobalLevel(preference: level, isVIP: isAccountVIP)
        guard preferredQuality != level || requestedQuality != resolved else { return }
        preferredQuality = level
        requestedQuality = resolved
        persistState(structureChanged: true)
        // 当前歌曲按新音质重新拉流，保留进度与播放状态。
        // 有单曲覆盖时不受影响：那一首要的就是它自己指定的音质。
        if let song = currentSong, playbackState.songID == song.id, qualityOverride(for: song.id) == nil {
            reloadCurrentSongForQualityChange()
        }
    }

    /// 账号 VIP 状态落定后调用。
    ///
    /// 只在偏好为「自动」时才可能改变实际档位；用户显式选过的音质一律不动。
    /// 但如果档位真的变了（比如登录后从「极高」变成「无损」），
    /// 正在播的歌要按新音质重拉 —— 否则用户看到设置已生效、耳朵里还是旧码率。
    public func setAccountIsVIP(_ value: Bool) {
        guard value != isAccountVIP else { return }
        isAccountVIP = value
        applyResolvedGlobalQuality()
    }

    /// 按当前偏好 + VIP 重新解析全局档位，必要时让当前歌曲重拉流。
    private func applyResolvedGlobalQuality() {
        let resolved = SongQualityPolicy.effectiveGlobalLevel(
            preference: preferredQuality, isVIP: isAccountVIP
        )
        guard resolved != requestedQuality else { return }
        requestedQuality = resolved
        if let song = currentSong, playbackState.songID == song.id, qualityOverride(for: song.id) == nil {
            reloadCurrentSongForQualityChange()
        }
    }

    // MARK: 单曲音质覆盖

    /// 为某一首歌单独指定音质。
    ///
    /// - Parameter level: nil = 取消覆盖，回到全局设置
    public func setQualityOverride(_ level: AudioQuality.QualityLevel?, for songID: String) {
        let normalized = level == .unknown ? nil : level
        if normalized == qualityOverride(for: songID) { return }
        if let normalized = normalized {
            songQualityOverrides.removeAll { $0.songID == songID }
            songQualityOverrides.insert(SongQualityOverride(songID: songID, level: normalized), at: 0)
            // 覆盖表只增不减会让它随听歌量无限膨胀；只保留最近改动的这些
            if songQualityOverrides.count > Self.maxSongQualityOverrides {
                songQualityOverrides.removeLast(songQualityOverrides.count - Self.maxSongQualityOverrides)
            }
        } else {
            songQualityOverrides.removeAll { $0.songID == songID }
        }
        saveSongQualityOverrides()
        // 当前这首立刻按新音质重拉（保留进度与播放状态）。
        //
        // 必须同时要求 `playbackState.songID` 仍指向它：顺序播放最后一首自然
        // 结束后状态是 `.idle`（`currentSong` 还留着），而 `pendingAutoplay`
        // 自上一次 beginPlay 起一直为 true —— 只比较 `currentSong` 的话，
        // 这里会把「换音质」执行成 `beginPlay(autoplay: true)`，已经停下的歌
        // 自己重新响起来。设置音质是偏好，不是播放命令。
        if let song = currentSong, song.id == songID, playbackState.songID == song.id {
            reloadCurrentSongForQualityChange()
        }
    }

    public func qualityOverride(for songID: String) -> AudioQuality.QualityLevel? {
        songQualityOverrides.first { $0.songID == songID }?.level
    }

    /// 这首歌实际会用到的音质
    public func effectiveQuality(for songID: String) -> AudioQuality.QualityLevel {
        SongQualityPolicy.effectiveLevel(override: qualityOverride(for: songID), global: requestedQuality)
    }

    /// 当前播放是否走了单曲音质覆盖（= 正在用网易源而不是本地缓存）
    public var currentSongUsesOverride: Bool {
        guard let song = currentSong else { return false }
        return qualityOverride(for: song.id) != nil
    }

    /// 换音质后重拉当前这首：进度与播放状态都保住
    private func reloadCurrentSongForQualityChange() {
        guard let song = currentSong, song.source == .netease else { return }
        // 播放源不存在时什么都不做。
        //
        // 冷启动恢复出的暂停态就是这种形态：`player == nil`、UI 上有
        // `currentSong`。若在这里 beginPlay，会真的去拉流、甚至启动整首歌的
        // 缓存下载 —— 而启动路径承诺「不点播放不拉流」；VIP 用户恢复登录态时
        // `setAccountIsVIP` → 档位从极高解析成无损，恰好每此都踩中。
        // 新音质不会丢：用户点播放时 `resume()` → `beginRestoredPlayback`
        // 会按当前的 `requestedQuality` 重建播放源。
        guard isLoadInFlight || playerItem != nil || recoveryError != nil else { return }
        let time = lastPlaybackPosition
        let autoplay = pendingAutoplay
        resetRecovery()
        beginPlay(song, restoreTime: time > 0 ? time : nil, autoplay: autoplay)
    }

    private func loadSongQualityOverrides() -> [SongQualityOverride] {
        PersistenceStore.shared.loadSetting(forKey: Self.songQualityOverridesKey, as: [SongQualityOverride].self) ?? []
    }

    private func saveSongQualityOverrides() {
        // UserDefaults 同步写：这是一次性的用户点击，不是高频路径
        PersistenceStore.shared.saveSetting(songQualityOverrides, forKey: Self.songQualityOverridesKey)
    }

    // MARK: - 结束处理

    private func handleTrackEnded() {
        pendingAutoplay = false
        cancelRecoveryWork()
        if let nextItem = queue.handleEnded() {
            play(song: nextItem.song)
        } else {
            // 最后一次时间回调可能停在结尾前一小段；补到结尾，
            // 再点播放才会判定为「已播完，从头来」，而不是在结尾处空放。
            if duration > 0 {
                currentTime = duration
                timePublisher.send(duration)
            }
            playbackState = .idle
            updateNowPlayingPlaybackState()
        }
    }

    // MARK: - 播放恢复

    func handlePlayError(_ error: Error, for song: Song) {
        guard currentSong?.id == song.id, recoveryError == nil else { return }
        let failure = MusicError.from(error)
        cancelRecoveryWork()
        let badCacheURL = isCurrentFromCache && failure == .damagedAudioCache ? sourceURL : nil
        detachCurrentItem()
        audioCache.setCurrentCachedSong(nil)
        if let badCacheURL {
            audioCache.invalidateDamagedItem(for: song.id, url: badCacheURL)
            bypassAudioCache = true
        }
        isCurrentFromCache = false
        isCurrentPreview = false
        actualQuality = nil
        currentTime = lastPlaybackPosition
        timePublisher.send(currentTime)
        if failure == .cancelled {
            pendingAutoplay = false
            playbackState = .paused(songID: song.id)
        } else {
            recoveryError = failure
            let message = failure.userFacingMessage
            playbackState = .failed(songID: song.id, reason: message)
            CTLog.playback.error("播放失败 [\(song.title)]: \(message)")
            scheduleRecovery()
        }
        updateNowPlayingPlaybackState()
        persistState()
    }

    func networkChanged(online: Bool) {
        networkOnline = online
        if online {
            scheduleRecovery()
        } else {
            retryTask?.cancel()
            retryTask = nil
            cancelCacheDownload()
        }
    }

    private func scheduleRecovery() {
        guard pendingAutoplay, networkOnline != false, retryTask == nil, let failure = recoveryError,
              let delay = recovery.delay(for: failure) else { return }
        let generation = currentGeneration
        retryTask = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, generation == currentGeneration, pendingAutoplay,
                  networkOnline != false else { return }
            recovery.consumeAttempt()
            retryCurrentSource()
        }
    }

    private func retryCurrentSource() {
        guard let song = currentSong, let failure = recoveryError else { return }
        pendingAutoplay = true
        if song.source == .netease, networkOnline == false, failure.isRetryable { return }
        let position = lastPlaybackPosition
        recoveryError = nil
        beginPlay(song, restoreTime: position > 0 ? position : nil, autoplay: true,
                  refreshURL: failure.isRetryable || failure == .noPlayableURL)
    }

    func playbackBeganWaiting() {
        guard pendingAutoplay, recoveryError == nil, !restoringPosition,
              let songID = playbackState.songID else { return }
        playbackState = .buffering(songID: songID)
        cancelCacheDownload()
        if sourceURL?.isFileURL == false { startStallWatch() }
    }

    func startStallWatch() {
        guard pendingAutoplay, recoveryError == nil, stallTask == nil,
              let item = playerItem, let song = currentSong else { return }
        let generation = currentGeneration
        let initialPosition = lastPlaybackPosition
        stallTask = Task { [weak self, weak item, sleep] in
            do { try await sleep(PlaybackRecovery.stallTimeout) } catch { return }
            guard let self, !Task.isCancelled, generation == currentGeneration,
                  let item, playerItem === item else { return }
            stallTask = nil
            guard pendingAutoplay, recoveryError == nil else { return }
            if !isUserSeeking, !restoringPosition, lastPlaybackPosition > initialPosition + 0.05 {
                if player?.timeControlStatus != .playing { startStallWatch() }
                return
            }
            handlePlayError(networkOnline == false ? MusicError.networkUnavailable : .playbackStalled, for: song)
        }
    }

    private func cancelStallWatch() {
        stallTask?.cancel()
        stallTask = nil
    }

    private func cancelRecoveryWork() {
        retryTask?.cancel()
        retryTask = nil
        cancelStallWatch()
        cancelCacheDownload()
    }

    private func resetRecovery() {
        recovery = PlaybackRecovery()
        recoveryError = nil
        bypassAudioCache = false
        attemptedCacheDownload = false
    }

    private func enqueueCacheIfReady(at time: TimeInterval, generation: UInt) {
        guard generation == currentGeneration, pendingAutoplay, !attemptedCacheDownload,
              networkOnline != false, let url = cacheCandidate, let song = currentSong,
              let item = playerItem else { return }
        let start = cachePlaybackStart ?? time
        cachePlaybackStart = start
        guard time - start >= 6 else { return }
        let bufferedAhead = item.loadedTimeRanges.contains {
            let range = $0.timeRangeValue
            let remaining = min(12, max(duration - time - 0.5, 0))
            return range.start.seconds <= time && range.end.seconds >= time + remaining
        }
        guard bufferedAhead else { return }
        cacheCandidate = nil
        cacheJob = audioCache.cacheInBackground(songID: song.id, sourceURL: url)
        attemptedCacheDownload = cacheJob != nil
    }

    /// - Parameter allowRetry: 暂停/拖动这类用户操作打断的下载，继续播放后应当重来；
    ///   网络或播放出错时不重来，免得在坏网络上反复下载同一首。
    private func cancelCacheDownload(allowRetry: Bool = false) {
        if let cacheJob {
            if allowRetry, let song = currentSong, let url = sourceURL, !url.isFileURL,
               audioCache.cachingSongIDs.contains(song.id) {
                cacheCandidate = url
                attemptedCacheDownload = false
            }
            audioCache.cancelCacheJob(cacheJob)
        }
        cacheJob = nil
        cachePlaybackStart = nil
    }

    // MARK: - 持久化

    private func makeSnapshot() -> PersistedQueue {
        let output = PlaybackVolumePolicy.output(volume: volume, isMuted: isMuted)
        return PersistedQueue(
            items: queue.items,
            currentIndex: queue.currentIndex,
            mode: queue.mode,
            currentTime: currentTime,
            volume: output.volume,
            isMuted: output.isMuted,
            requestedQuality: requestedQuality,
            playbackRate: playbackRate
        )
    }

    /// 落盘走后台合并写：主线程只取不可变快照，编码与写文件都在后台 actor。
    /// `structureChanged` 标注这次调用是否因队列结构变化（增删/重排/换歌/换模式/换音质）
    /// 而来，进度更新与暂停不算结构变化 —— 便于将来进一步做差异化落盘。
    private func persistState(structureChanged: Bool = false) {
        lastProgressSaveAt = Date()
        let snapshot = makeSnapshot()
        Task { await PersistenceStore.PersistenceWriter.shared.schedule(queue: snapshot) }
    }

    /// 播放进度节流保存（时间观察者高频调用，间隔内至多落盘一次）
    private func persistProgressThrottled() {
        let now = Date()
        guard now.timeIntervalSince(lastProgressSaveAt) >= progressSaveInterval,
              let item = queue.currentItem else { return }
        lastProgressSaveAt = now
        let progress = PersistenceStore.PersistedProgress(itemID: item.id, currentTime: currentTime)
        Task { await PersistenceStore.PersistenceWriter.shared.schedule(progress: progress) }
    }

    /// 立即保存最新状态（退出、显式边界）
    public func persistNow() async {
        await PersistenceStore.PersistenceWriter.shared.persistAndFlush(
            queue: makeSnapshot(), recentSongs: recentlyPlayed
        )
    }

    /// 从队列文件恢复队列、音量、倍速与「当前曲目」。
    ///
    /// `restorePosition` 对应设置页的「启动时保留上次播放进度」：
    /// 关闭时进度从 0 开始（点播放即从头播），开启时记住上次位置。
    @discardableResult
    private func loadPersistedState(restorePosition: Bool) -> Bool {
        guard let data = PersistenceStore.shared.loadQueue() else { return false }
        queue.items = ManagedLocalFileResolver.resolve(data.items)
        // 上下限都要夹：items 为空时 count-1 == -1，原先只夹上限会得到 -2 之类的非法下标
        queue.currentIndex = data.items.isEmpty
            ? -1
            : max(0, min(data.currentIndex, data.items.count - 1))
        queue.mode = data.mode
        let output = PlaybackVolumePolicy.output(volume: data.volume, isMuted: data.isMuted)
        volume = output.volume
        isMuted = output.isMuted
        requestedQuality = data.requestedQuality
        // 倍速此前只写不读：`makeSnapshot` 每次都存、`PersistedQueue` 还专门给了
        // `= 1.0` 默认值兼容旧文件，可 `loadPersistedState` 从来没读过它，
        // 于是「重启后保留倍速」这个承诺（写进代码注释的）根本没实现。
        // 夹到可选档位内：旧文件里存过任意浮点数的话不该带进来。
        playbackRate = Self.resolveRestoredPlaybackRate(data.playbackRate)
        currentSong = queue.currentItem?.song
        duration = currentSong?.duration ?? 0
        currentTime = PlaybackRestorePolicy.restoredPosition(
            saved: data.currentTime, restorePosition: restorePosition && queue.items.indices.contains(data.currentIndex),
            duration: duration
        )
        lastPlaybackPosition = currentTime

        // 恢复位置但不自动出声；实际重建播放器发生在用户点击播放
        if let song = currentSong {
            playbackState = .paused(songID: song.id)
        }
        // 恢复态是「暂停」：显式关掉播放意图，否则此时的换音质/换歌等
        // 重建路径会把 pendingAutoplay 的初值 true 当成「用户想播放」而突然出声
        pendingAutoplay = false
        return currentSong != nil
    }

    /// 换歌时解绑当前 item：移除观察者与通知，但**保留 AVPlayer 实例**。
    ///
    /// 原先 `cleanupPlayer()` 每次都 `player = nil` 再 `AVPlayer(playerItem:)` 新建。
    /// AVPlayer 持有音频会话、解码管线与输出路由，反复构造/销毁会在曲目切换处
    /// 产生额外中断与延迟尖峰、CPU 峰值更高（每次重新协商解码器），
    /// 也让「无缝切歌」无法实现。
    private func detachCurrentItem() {
        seekTask?.cancel()
        seekTask = nil
        isUserSeeking = false
        probeTask?.cancel()
        probeTask = nil
        sourceURL = nil
        cacheCandidate = nil
        itemReady = false
        restoringPosition = false
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        statusObserver?.invalidate()
        bufferObserver?.invalidate()
        statusObserver = nil
        bufferObserver = nil
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let errorObserver = errorObserver {
            NotificationCenter.default.removeObserver(errorObserver)
        }
        endObserver = nil
        errorObserver = nil
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        stallObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerItem = nil
    }

    /// 彻底销毁播放器（退出播放、App 停止等边界）
    private func teardownPlayer() {
        detachCurrentItem()
        player = nil
    }

    /// 停止并解绑播放源。暂停时删掉当前项，只选中后继曲目，等用户再次点播放。
    private func stopPlayback(selecting song: Song? = nil) {
        // 递增代次使所有在途请求/回调作废（generation 校验失败，不再写状态、不再重建播放器）
        currentGeneration += 1
        pendingAutoplay = false
        cancelRecoveryWork()
        resetRecovery()
        #if os(iOS)
        interruptionShouldResume = false
        #endif
        loadTask?.cancel()
        loadTask = nil
        isLoadInFlight = false
        // 停止/清队列后系统媒体中心的封面任务没有意义：不取消的话它会在
        // 停止之后继续下载、解码，并把大图写进封面缓存
        artworkTask?.cancel()
        artworkTask = nil
        // 停止播放是彻底边界：销毁播放器实例，避免空转的解码器与音频会话
        teardownPlayer()
        currentSong = song
        duration = song?.duration ?? 0
        currentTime = 0
        timePublisher.send(0)
        bufferedTime = 0
        pendingRestoreTime = nil
        isCurrentPreview = false
        actualQuality = nil
        isCurrentFromCache = false
        // 复位缓存保护：换歌/停止后上一首的缓存文件不再被占用
        audioCache.setCurrentCachedSong(nil)
        lastPlaybackPosition = 0
        if let song {
            playbackState = .paused(songID: song.id)
            updateNowPlayingInfo(loadArtwork: false)
        } else {
            playbackState = .idle
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        updateNowPlayingPlaybackState()
        persistState(structureChanged: true)
    }

    #if os(iOS)
    private var interruptionShouldResume = false
    private var audioSessionInterrupted = false
    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        audioSessionInterrupted = false
    }

    private func setupAudioSessionNotifications() {
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.audioSessionInterrupted = true
                    let shouldResume = self.pendingAutoplay
                    self.pause()
                    self.interruptionShouldResume = shouldResume
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    self.audioSessionInterrupted = false
                    if self.interruptionShouldResume && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { self.resume() }
                    self.interruptionShouldResume = false
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        }
    }
    #endif

    // MARK: - 系统媒体控制

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        // (command, token) 必须成对保存：removeTarget 定义在 MPRemoteCommand 上。
        // 否则将来若重建实例（或测试反复访问），同一按键会触发 N 次
        keepRemoteTarget(center.playCommand, center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        })
        keepRemoteTarget(center.pauseCommand, center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        })
        keepRemoteTarget(center.togglePlayPauseCommand, center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        })
        keepRemoteTarget(center.nextTrackCommand, center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        })
        keepRemoteTarget(center.previousTrackCommand, center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        })
        keepRemoteTarget(center.changePlaybackPositionCommand, center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.commitSeek(to: event.positionTime) }
            return .success
        })
    }

    /// 封面回调必须 nonisolated：MediaPlayer 在内部队列（*/accessQueue）同步调用它，
    /// 若在 @MainActor 上下文中构造闭包会继承隔离性，触发 dispatch_assert_queue 崩溃（SIGTRAP）
    private nonisolated static func makeArtworkRequestHandler(
        image: PlatformImage
    ) -> (CGSize) -> PlatformImage {
        { _ in image }
    }

    /// 刷新系统媒体中心（锁屏 / 控制中心 / 菜单栏）的曲目信息。
    ///
    /// - Parameter loadArtwork: 启动恢复时传 false：只写标题/歌手/专辑（纯内存），
    ///   封面等首次播放时再加载 —— 启动路径不做任何网络请求。
    private func updateNowPlayingInfo(loadArtwork: Bool = true) {
        guard let song = currentSong else { return }
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artistNames,
            MPMediaItemPropertyAlbumTitle: song.album?.name ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playbackState.isPlaying ? Double(playbackRate) : 0.0,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

          guard loadArtwork else { return }
          guard let coverURL = song.coverURL else { return }
          // 异步封面：仅在歌曲未变时写入，避免快速切歌时旧封面/旧信息覆盖新歌曲。
          // 复用 CoverLoader（已有 NSCache + 磁盘缓存 + 在途去重），
          // 原先走 URLSession.shared 是主线程解码 + 无缓存 + 无取消，
          // 快速切歌 10 次会有 10 个并发下载都跑完。
          let songID = song.id
          let generation = currentGeneration
          artworkTask?.cancel()
          artworkTask = Task { [weak self] in
              // 400pt @2x=800px（iOS @3x=1200px）足够锁屏/控制中心使用。
              // 原先 600pt 在 macOS 每张 1200px≈5.5MB、iOS 1800px≈13MB，
              // 会把封面内存缓存顶满（Windows 版已把系统缩略图收敛到同量级）。
              guard let image = await CoverLoader.shared.load(url: coverURL, pointSize: 400),
                    !Task.isCancelled else { return }
              guard let self,
                    self.currentSong?.id == songID,
                    generation == self.currentGeneration else { return }
              let handler = Self.makeArtworkRequestHandler(image: image)
              let artwork = MPMediaItemArtwork(boundsSize: image.size, requestHandler: handler)
              MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] = artwork
          }
      }

    private func updateNowPlayingElapsedTime() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
    }

    private func updateNowPlayingPlaybackState() {
        // 写 rate 之前必须先把 elapsed 定位到当前进度：系统拿到 rate=0 时
        // 会在**字典里的旧 elapsed** 上冻结时间轴，暂停/缓冲/切歌时进度会
        // 回跳或冻结在错误位置（Windows 版每次状态变化都同步 Position）。
        updateNowPlayingElapsedTime()
        let rate: Double = playbackState.isPlaying ? Double(playbackRate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = rate
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = playbackState.isPlaying ? .playing : .paused
        #endif
    }
}

// MARK: - 持久化数据结构
struct PersistedQueue: Codable {
    var items: [QueueItem]
    var currentIndex: Int
    var mode: PlayMode
    var currentTime: TimeInterval
    var volume: Float
    var isMuted: Bool
    var requestedQuality: AudioQuality.QualityLevel
    /// 倍速
    var playbackRate: Float = 1.0
}

extension PersistedQueue {
    /// 容错解码：`playbackRate` 是后加字段，旧 `queue.json` 里没有。
    ///
    /// 上面属性声明里的 `= 1.0` **不能**兼容旧文件 —— 合成 `init(from:)` 仍会
    /// 调 `decode` 要求 key 存在，缺了就抛 `keyNotFound`，整份队列连同当前歌曲、
    /// 进度、音量、音质一起被丢弃。（与 `Artist.alias` 同一个坑。）
    ///
    /// 放在扩展里：这样 memberwise init 仍然可用（`makeSnapshot` 依赖它）。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decode([QueueItem].self, forKey: .items)
        currentIndex = try c.decode(Int.self, forKey: .currentIndex)
        mode = try c.decode(PlayMode.self, forKey: .mode)
        currentTime = try c.decode(TimeInterval.self, forKey: .currentTime)
        volume = try c.decode(Float.self, forKey: .volume)
        isMuted = try c.decode(Bool.self, forKey: .isMuted)
        requestedQuality = try c.decode(AudioQuality.QualityLevel.self, forKey: .requestedQuality)
        playbackRate = try c.decodeIfPresent(Float.self, forKey: .playbackRate) ?? 1.0
    }
}

/// MPRemoteCommand target 的持有者。
///
/// 单独抽出来是因为 Swift 6 下 `deinit` 是 nonisolated 的，无法直接访问
/// `@MainActor` 隔离的存储属性；这个盒子是不可变的快照 + 内部加锁的注册表。
private final class RemoteCommandBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(MPRemoteCommand, Any)] = []

    func add(command: MPRemoteCommand, token: Any) {
        lock.lock()
        storage.append((command, token))
        lock.unlock()
    }

    func removeAllTargets() {
        lock.lock()
        let snapshot = storage
        storage.removeAll()
        lock.unlock()
        for (command, token) in snapshot { command.removeTarget(token) }
    }
}
