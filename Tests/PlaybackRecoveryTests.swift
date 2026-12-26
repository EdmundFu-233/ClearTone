import AVFoundation
import XCTest

private actor RecoveryClock {
    private struct Waiter {
        let delay: Duration
        let continuation: CheckedContinuation<Void, Never>
    }
    private var waiters: [Waiter] = []
    var delays: [Duration] { waiters.map(\.delay) }

    func sleep(for delay: Duration) async throws {
        await withCheckedContinuation { waiters.append(Waiter(delay: delay, continuation: $0)) }
        try Task.checkCancellation()
    }

    func release(_ delay: Duration) {
        if let index = waiters.firstIndex(where: { $0.delay == delay }) {
            waiters.remove(at: index).continuation.resume()
        }
    }

    func releaseAll() {
        for waiter in waiters { waiter.continuation.resume() }
        waiters.removeAll()
    }
}

@MainActor
final class PlaybackRecoveryTests: XCTestCase {
    private var directory: URL!
    private var player: PlayerController!
    private var clock: RecoveryClock!
    private var cache: AudioCacheManager!
    private var audio: URL { directory.appendingPathComponent("tone.wav") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000))
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: audio, settings: format.settings).write(from: buffer)
        let clock = RecoveryClock()
        self.clock = clock
        cache = AudioCacheManager(cacheDirectory: directory.appendingPathComponent("Cache"))
        player = PlayerController(audioCache: cache, sleep: { try await clock.sleep(for: $0) }, connectToSystem: false)
    }

    override func tearDown() async throws {
        player.clearQueue()
        await clock.releaseAll()
        try FileManager.default.removeItem(at: directory)
    }

    private func song(_ id: String) -> Song { Song(id: id, title: id, artists: [], duration: 20, source: .netease) }

    private func wait(_ test: @MainActor () async -> Bool) async throws {
        for _ in 0..<250 {
            if await test() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for playback condition")
        throw MusicError.requestTimeout
    }

    func testQueuedSongCanStartWithoutCurrentSongAndPausedRemovalStaysSilent() async throws {
        let gate = ManualGate()
        defer { gate.open() }
        let provider = GatedProvider(gate: gate, url: audio)
        player.setProvider(provider)
        XCTAssertFalse(player.canPlayOrResume)
        player.appendToQueue([song("first"), song("second")])
        XCTAssertNil(player.currentSong)
        XCTAssertTrue(player.canPlayOrResume)
        player.togglePlayPause()
        try await wait { await provider.callCount == 1 }
        player.pause()
        player.removeFromQueue(itemID: player.queue.items[0].id)
        XCTAssertEqual(player.currentSong?.id, "second")
        XCTAssertEqual(player.playbackState, .paused(songID: "second"))
        XCTAssertEqual(player.currentTime, 0)
        XCTAssertEqual(player.recentlyPlayed.map(\.id), ["first"])

        // 放行已删除歌曲的旧请求，再手动起播。队列编辑不能提前请求第二首。
        gate.open()
        player.commitSeek(to: 5)
        player.togglePlayPause()
        try await wait { self.player.playbackState.isPlaying }
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.songID), ["first", "second"])
        XCTAssertGreaterThanOrEqual(player.currentTime, 5)
        XCTAssertEqual(player.recentlyPlayed.map(\.id), ["second", "first"])
        player.removeFromQueue(itemID: player.queue.items[0].id)
        XCTAssertFalse(player.canPlayOrResume)
    }

    func testSeekWhileFetchingCommitsOnlyLatestPositionToAudio() async throws {
        let gate = ManualGate()
        defer { gate.open() }
        let provider = GatedProvider(gate: gate, url: audio)
        player.setProvider(provider)
        player.play(songs: [song("delayed")])
        try await wait { await provider.callCount == 1 }
        player.previewSeek(to: -12)
        XCTAssertEqual(player.currentTime, 0)
        player.commitSeek(to: 99)
        XCTAssertEqual(player.currentTime, 20)
        player.commitSeek(to: 6)
        player.commitSeek(to: .nan)
        XCTAssertEqual(player.currentTime, 6)
        gate.open()
        // 等真实时钟前进，不能只测拖动时预先写入的 UI 数字。
        try await wait { self.player.playbackState.isPlaying && self.player.currentTime > 6.1 }
        XCTAssertLessThan(player.currentTime, 9)
        let count = await provider.callCount
        XCTAssertEqual(count, 1)
    }

    func testSeekDuringRetryIsUsedByReplacementItem() async throws {
        let url = audio
        let provider = GatedProvider { _, count in
            if count == 1 { throw MusicError.requestTimeout }
            return PlayableURL(url: url, quality: AudioQuality(level: .exhigh))
        }
        player.setProvider(provider)
        player.play(songs: [song("retry")])
        try await wait { await self.clock.delays == [.seconds(1)] }
        player.commitSeek(to: 8)
        await clock.release(.seconds(1))
        try await wait { self.player.playbackState.isPlaying && self.player.currentTime > 8.1 }
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.forceRefresh), [false, true])
    }

    func testGlobalQualityChangeLeavesLocalSourceAttached() async throws {
        player.play(songs: [Song(id: "local", title: "local", artists: [], duration: 20,
                                 source: .local, localFileURL: audio)])
        try await wait { self.player.playbackState.isPlaying }
        player.setRequestedQuality(.standard)
        XCTAssertEqual(player.sourceURL, audio)
        XCTAssertTrue(player.playbackState.isPlaying)
    }

    func testFirstTimeoutRetriesSameSongAndCancellationStopsImmediately() async throws {
        let url = audio
        let provider = GatedProvider { _, count in
            if count == 1 { throw URLError(.timedOut) }
            return PlayableURL(url: url, quality: AudioQuality(level: .exhigh))
        }
        player.setProvider(provider)
        player.play(songs: [song("before"), song("target"), song("after")], startAt: 1)
        try await wait { await self.clock.delays == [.seconds(1)] }
        let firstCount = await provider.callCount
        XCTAssertEqual(firstCount, 1)
        await clock.release(.seconds(1))
        try await wait { self.player.playbackState.isPlaying }
        XCTAssertEqual(player.sourceURL, url)
        XCTAssertEqual(player.queue.currentIndex, 1)
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.songID), ["target", "target"])
        XCTAssertEqual(requests.map(\.forceRefresh), [false, true])

        let cancelled = GatedProvider { _, _ in throw CancellationError() }
        player.setProvider(cancelled)
        player.play(songs: [song("cancelled")])
        try await wait { self.player.playbackState == .paused(songID: "cancelled") }
        let delays = await clock.delays
        let cancelledCount = await cancelled.callCount
        XCTAssertEqual(delays, [])
        XCTAssertEqual(cancelledCount, 1)
    }

    func testCDNRejectionAndNetworkRecoveryPreserveQueueAndConfirmedPosition() async throws {
        let old = audio
        let new = directory.appendingPathComponent("fresh.wav")
        try FileManager.default.copyItem(at: old, to: new)
        let provider = GatedProvider { request, _ in
            PlayableURL(url: request.forceRefresh ? new : old, quality: AudioQuality(level: .exhigh))
        }
        let target = song("target")
        player.setProvider(provider)
        player.play(songs: [song("first"), target, song("last")], startAt: 1)
        try await wait { self.player.playbackState.isPlaying }
        player.commitSeek(to: 5)
        try await wait { self.player.currentTime > 5.1 }
        let position = player.currentTime
        player.networkChanged(online: false)
        let cdnError = PlaybackItemError.classify(nil, isCache: false, isRemote: true, httpStatus: 403)
        XCTAssertEqual(cdnError, .streamURLInvalid)
        player.handlePlayError(cdnError, for: target)
        XCTAssertEqual(player.queue.currentIndex, 1)
        XCTAssertEqual(player.currentTime, position)
        let disconnectedCount = await provider.callCount
        let offlineDelays = await clock.delays
        XCTAssertEqual(disconnectedCount, 1)
        XCTAssertEqual(offlineDelays, [])

        player.networkChanged(online: true)
        try await wait { await self.clock.delays == [.seconds(1)] }
        await clock.release(.seconds(1))
        try await wait { self.player.playbackState.isPlaying && self.player.sourceURL == new }
        XCTAssertEqual(player.queue.currentIndex, 1)
        // seek 完成回调先写入原值，随后 AVPlayer 时间观察者报告 600 时基下的实际落点。
        let seekPosition = CMTime(seconds: position, preferredTimescale: 600).seconds
        XCTAssertGreaterThanOrEqual(player.currentTime, min(position, seekPosition))
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.forceRefresh), [false, true])
    }

    func testStallWaitsForAVPlayerAndRebuildsAtSavedProgress() async throws {
        let url = audio
        let provider = GatedProvider { _, _ in PlayableURL(url: url, quality: AudioQuality(level: .lossless)) }
        player.setProvider(provider)
        player.play(songs: [song("stalled"), song("next")])
        try await wait { self.player.playbackState.isPlaying }
        player.commitSeek(to: 4)
        try await wait { self.player.currentTime > 4.1 }
        let position = player.currentTime
        player.playbackBeganWaiting()
        player.startStallWatch()
        try await wait { await self.clock.delays.contains(.seconds(15)) }
        let before = await provider.callCount
        XCTAssertEqual(before, 1)
        await clock.release(.seconds(15))
        try await wait { await self.clock.delays.contains(.seconds(1)) }
        await clock.release(.seconds(1))
        try await wait { self.player.playbackState.isPlaying }
        // 恢复位置经 CMTime(timescale: 600) 取整，会比记录值小不到 1/600 秒
        XCTAssertGreaterThanOrEqual(player.currentTime, position - 1.0 / 600)
        XCTAssertEqual(player.queue.currentIndex, 0)
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.forceRefresh), [false, true])
    }

    func testFailureBeforeAndAfterPauseRequiresExplicitResume() async throws {
        for pauseFirst in [false, true] {
            let gate = ManualGate()
            let url = audio
            let provider = GatedProvider { _, count in
                if count == 1 {
                    await gate.wait()
                    throw MusicError.requestTimeout
                }
                return PlayableURL(url: url, quality: AudioQuality(level: .exhigh))
            }
            player.setProvider(provider)
            player.play(songs: [song("paused")])
            try await wait { await provider.callCount == 1 }
            if pauseFirst { player.pause() }
            gate.open()
            try await wait { if case .failed = self.player.playbackState { return true }; return false }
            if !pauseFirst {
                try await wait { await self.clock.delays.contains(.seconds(1)) }
                player.pause()
            }
            await clock.releaseAll()
            await Task.yield()
            let pausedCalls = await provider.callCount
            XCTAssertEqual(pausedCalls, 1)
            XCTAssertFalse(player.playbackState.isPlayIntentActive)
            player.resume()
            try await wait { self.player.playbackState.isPlaying }
            let calls = await provider.callCount
            XCTAssertEqual(calls, 2)
            player.clearQueue()
        }
    }

    func testBackoffCannotCrossSongClearOrQualityChange() async throws {
        for action in ["switch", "clear", "quality"] {
            let url = audio
            let provider = GatedProvider { _, count in
                if count == 1 { throw MusicError.requestTimeout }
                return PlayableURL(url: url, quality: AudioQuality(level: .lossless))
            }
            player.setProvider(provider)
            player.play(songs: [song("old"), song("new")])
            try await wait { await self.clock.delays == [.seconds(1)] }
            switch action {
            case "switch": player.next()
            case "clear": player.clearQueue()
            default: player.setQualityOverride(.lossless, for: "old")
            }
            await clock.release(.seconds(1))
            if action == "clear" {
                XCTAssertNil(player.currentSong)
                XCTAssertEqual(player.playbackState, .idle)
            } else {
                try await wait { self.player.playbackState.isPlaying }
                XCTAssertEqual(player.currentSong?.id, action == "switch" ? "new" : "old")
            }
            let requests = await provider.requests
            XCTAssertEqual(requests.count, action == "clear" ? 1 : 2)
            XCTAssertTrue(requests.allSatisfy { !$0.forceRefresh })
            if action == "quality" { XCTAssertEqual(requests.last?.quality, .lossless) }
            player.setQualityOverride(nil, for: "old")
            player.clearQueue()
        }
    }

    func testRepeatedTransientFailureStopsAtBoundAndKeepsSong() async throws {
        let provider = GatedProvider { _, _ in throw MusicError.apiError(code: 503, message: "temporary") }
        player.setProvider(provider)
        player.play(songs: [song("current"), song("next")])
        for delay in [Duration.seconds(1), .seconds(2), .seconds(4)] {
            try await wait { await self.clock.delays == [delay] }
            await clock.release(delay)
        }
        try await wait { await provider.callCount == 4 }
        try await wait { if case .failed = self.player.playbackState { return true }; return false }
        let delays = await clock.delays
        XCTAssertEqual(delays, [])
        XCTAssertEqual(player.queue.currentIndex, 0)
    }

    func testCorruptCacheIsIsolatedAndWaitsForConnectivity() async throws {
        for format in [AudioCacheManager.CacheFormat.opusCAF, .aacM4A] {
            let target = song("corrupt")
            let cacheDirectory = directory.appendingPathComponent(format.fileExtension)
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let damaged = cacheDirectory.appendingPathComponent("corrupt.\(format.fileExtension)")
            let keep = cacheDirectory.appendingPathComponent("keep.\(format.fileExtension)")
            try Data(repeating: 0, count: 512).write(to: damaged)
            try Data(repeating: 0, count: 512).write(to: keep)
            let cache = AudioCacheManager(cacheDirectory: cacheDirectory, format: format)
            let clock = try XCTUnwrap(clock)
            player = PlayerController(audioCache: cache, sleep: { try await clock.sleep(for: $0) }, connectToSystem: false)
            let url = audio
            let provider = GatedProvider { _, _ in PlayableURL(url: url, quality: AudioQuality(level: .lossless)) }
            player.setProvider(provider)
            player.networkChanged(online: false)
            player.play(songs: [target, song("keep")])
            try await wait {
                self.player.playbackState == .failed(songID: "corrupt", reason: MusicError.damagedAudioCache.userFacingMessage)
            }
            XCTAssertNil(cache.cachedItem(for: "corrupt"))
            XCTAssertNotNil(cache.cachedItem(for: "keep"))
            XCTAssertEqual(player.queue.currentIndex, 0)
            let stoppedCalls = await provider.callCount
            XCTAssertEqual(stoppedCalls, 0)
            player.networkChanged(online: true)
            try await wait { await clock.delays == [.seconds(1)] }
            await clock.release(.seconds(1))
            try await wait { self.player.playbackState.isPlaying }
            XCTAssertFalse(player.isCurrentFromCache)
            XCTAssertEqual(player.sourceURL, url)
            XCTAssertEqual(player.queue.currentIndex, 0)
            player.clearQueue()
        }
    }

    func testLateURLForOldSongCannotDownloadOrReplaceCurrentItem() async throws {
        let oldGate = ManualGate()
        defer { oldGate.open() }
        let counter = DownloadCounter()
        let builder: AudioCacheManager.CacheBuilder = { _, _, _ in
            await counter.increment()
            throw MusicError.cancelled
        }
        let cache = AudioCacheManager(cacheDirectory: directory.appendingPathComponent("Late"), buildCache: builder)
        let clock = try XCTUnwrap(clock)
        player = PlayerController(audioCache: cache, sleep: { try await clock.sleep(for: $0) }, connectToSystem: false)
        let returned = expectation(description: "old URL returned")
        let good = audio
        let provider = GatedProvider { request, _ in
            if request.songID == "old" {
                await oldGate.wait()
                returned.fulfill()
                return PlayableURL(url: URL(string: "https://example.invalid/old")!, quality: AudioQuality(level: .lossless))
            }
            return PlayableURL(url: good, quality: AudioQuality(level: .exhigh))
        }
        player.setProvider(provider)
        player.play(songs: [song("old"), song("new")])
        try await wait { await provider.callCount == 1 }
        player.next()
        try await wait { self.player.playbackState.isPlaying }
        oldGate.open()
        await fulfillment(of: [returned], timeout: 2)
        try await Task.sleep(for: .milliseconds(20))
        let downloads = await counter.count
        XCTAssertEqual(downloads, 0)
        XCTAssertTrue(cache.cachingSongIDs.isEmpty)
        XCTAssertEqual(player.currentSong?.id, "new")
        XCTAssertEqual(player.sourceURL, good)
    }

    private actor DownloadCounter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    func testNetworkAndInterruptionDoNotInvalidateCachedAudio() throws {
        let decode = NSError(domain: AVFoundationErrorDomain, code: AVError.decodeFailed.rawValue)
        let interrupted = NSError(domain: AVFoundationErrorDomain, code: AVError.decoderTemporarilyUnavailable.rawValue,
                                  userInfo: [NSUnderlyingErrorKey: decode])
        let network = NSError(domain: AVFoundationErrorDomain, code: AVError.decodeFailed.rawValue,
                              userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
        XCTAssertEqual(PlaybackItemError.classify(decode, isCache: true, isRemote: false), .damagedAudioCache)
        XCTAssertNotEqual(PlaybackItemError.classify(interrupted, isCache: true, isRemote: false), .damagedAudioCache)
        XCTAssertEqual(PlaybackItemError.classify(network, isCache: true, isRemote: false), .networkUnavailable)
    }
}
