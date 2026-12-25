import XCTest

/// 代码审查发现的几处状态机问题的回归测试。
private actor ReviewProvider: MusicProvider {
    let identifier = "review"
    let displayName = "review"
    private let idGate: ManualGate?
    private(set) var idCalls = 0
    private(set) var pages: [Int] = []
    private var pageGate: ManualGate?

    init(idGate: ManualGate? = nil) { self.idGate = idGate }

    func holdNextPage(_ gate: ManualGate) { pageGate = gate }

    private func song(_ id: String) -> Song { Song(id: id, title: id, artists: [], source: .netease) }

    func fetchQRCodeKey() async throws -> String { "" }
    func fetchQRCodeImage(key: String) async throws -> URL { URL(string: "https://e.invalid")! }
    func checkQRCodeStatus(key: String) async throws -> QRLoginStatus { .waitingScan }
    func logout() async throws {}
    func fetchAccountInfo() async throws -> AccountInfo? { nil }
    func search(query: String, type: SearchType, page: Int, limit: Int) async throws -> SearchResult { SearchResult() }
    func fetchPlaylistDetail(id: String) async throws -> PlaylistDetail {
        PlaylistDetail(playlist: Playlist(id: id, name: id, source: .netease), tracks: [], totalTrackCount: 250)
    }
    /// 标称 250 首，其中 42 号已下架：第 1 页只有 99 首
    func fetchPlaylistTracks(id: String, page: Int, limit: Int) async throws -> [Song] {
        pages.append(page)
        if page > 1, let gate = pageGate { pageGate = nil; await gate.wait() }
        let range = ((page - 1) * limit)..<min(page * limit, 250)
        return range.filter { $0 != 42 }.map { song("\($0)") }
    }
    func fetchAlbumDetail(id: String) async throws -> PlaylistDetail { try await fetchPlaylistDetail(id: id) }
    func fetchArtistDetail(id: String) async throws -> ArtistDetail {
        ArtistDetail(artist: Artist(id: id, name: id), hotSongs: [], albums: [])
    }
    func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel) async throws -> PlayableURL { throw MusicError.noPlayableURL }
    func fetchLyrics(songID: String) async throws -> LyricResult { LyricResult(lines: [], hasWordTiming: false, isPureMusic: true) }
    func fetchUserPlaylists() async throws -> [Playlist] { [] }
    func fetchLikedSongs() async throws -> [Song] { ["a", "b", "c"].map(song) }
    func fetchLikedSongIDs() async throws -> [String] {
        idCalls += 1
        if idCalls == 1, let idGate { await idGate.wait() }
        return ["a", "b", "c"]
    }
    func likeSong(id: String, like: Bool) async throws {}
    func fetchRecommendPlaylists() async throws -> [Playlist] { [] }
    func fetchDailyRecommendSongs() async throws -> [Song] { [] }
}

@MainActor
final class ReviewRegressionTests: XCTestCase {
    private func song(_ id: String) -> Song { Song(id: id, title: id, artists: [], source: .netease) }

    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("等待超时")
    }

    // MARK: 队列

    func testShuffleHonoursPlayNext() {
        for _ in 0..<50 {
            var queue = PlayQueue()
            queue.mode = .shuffle
            queue.replace(with: (0..<50).map { song("\($0)") })
            queue.insertNext(song("second"))
            queue.insertNext(song("first"))
            XCTAssertEqual(queue.next()?.song.id, "first")
            XCTAssertEqual(queue.handleEnded()?.song.id, "second")
            XCTAssertFalse(["first", "second"].contains(queue.next()?.song.id ?? ""))
        }
    }

    func testPlayNextIsConsumedOnceEvenAcrossModes() {
        var queue = PlayQueue()
        queue.replace(with: (0..<5).map { song("\($0)") })
        queue.insertNext(song("wanted"))
        XCTAssertEqual(queue.next()?.song.id, "wanted")
        queue.mode = .shuffle
        XCTAssertNotEqual(queue.next()?.song.id, "wanted")
    }

    func testQueueWithoutPlayNextKeyStillDecodes() throws {
        var queue = PlayQueue()
        queue.replace(with: [song("a")])
        let data = try JSONEncoder().encode(queue)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("playNextIDs"))
        XCTAssertEqual(try JSONDecoder().decode(PlayQueue.self, from: data).count, 1)
    }

    // MARK: iOS 歌单分页

    func testPlayAllSurvivesMissingTracks() async {
        let session = MobileCollectionSession(provider: ReviewProvider())
        await session.load(.playlist("x"))
        XCTAssertTrue(session.hasMore)
        let all = await session.preparePlayAll()
        XCTAssertEqual(all?.count, 249)
        XCTAssertFalse(session.hasMore)
    }

    func testPlayAllWaitsForLoadMoreInFlight() async throws {
        let provider = ReviewProvider()
        let gate = ManualGate()
        let session = MobileCollectionSession(provider: provider)
        await session.load(.playlist("x"))
        await provider.holdNextPage(gate)
        let more = Task { await session.loadMore() }
        try await wait { session.isLoadingMore }
        let play = Task { await session.preparePlayAll() }
        try await wait { session.isPreparingPlayAll }
        gate.open()
        await more.value
        let all = await play.value
        XCTAssertEqual(all?.count, 249)
        XCTAssertNil(session.playAllError)
    }

    func testReturningToLoadedCollectionKeepsPages() async {
        let provider = ReviewProvider()
        let session = MobileCollectionSession(provider: provider)
        await session.load(.playlist("x"))
        await session.loadMore()
        let count = session.songs.count
        session.cancel()
        await session.load(.playlist("x"))
        XCTAssertEqual(session.songs.count, count)
        let pages = await provider.pages
        XCTAssertEqual(pages, [1, 2])
    }

    func testRefreshReleasesPreparingFlag() async throws {
        let provider = ReviewProvider()
        let gate = ManualGate()
        let session = MobileCollectionSession(provider: provider)
        await session.load(.playlist("x"))
        await provider.holdNextPage(gate)
        let play = Task { await session.preparePlayAll() }
        try await wait { session.isPreparingPlayAll }
        await session.load(.playlist("x"), forceRefresh: true)
        XCTAssertFalse(session.isPreparingPlayAll)
        gate.open()
        _ = await play.value
        XCTAssertFalse(session.isPreparingPlayAll)
    }

    // MARK: 收藏

    func testLikeDuringLoadDoesNotLoseLibrary() async throws {
        let owner = "review-like"
        defer { PersistenceStore.shared.clearCachedLikedSongs(owner: owner) }
        let gate = ManualGate()
        let provider = ReviewProvider(idGate: gate)
        let app = AppState(provider: provider)
        app.didLogin(account: AccountInfo(userID: owner, nickname: "n", avatarURL: nil, isVIP: false))
        try await wait { await provider.idCalls == 1 }
        _ = await app.toggleLike(song("new"))
        XCTAssertTrue(PersistenceStore.shared.loadCachedLikedSongIDs(owner: owner).isEmpty, "残缺集合不得落盘")
        gate.open()
        try await wait { app.isLiked("a") && !app.isLoadingLikedSongs }
        XCTAssertEqual(Set(PersistenceStore.shared.loadCachedLikedSongIDs(owner: owner)), ["a", "b", "c"])
    }

    // MARK: 导航

    func testBackRestoresEachDetail() {
        let app = AppState(provider: ReviewProvider())
        app.openAlbum("A")
        app.openArtist("X")
        app.openArtist("Y")
        app.openAlbum("B")
        app.openAlbum("B")
        app.goBack()
        XCTAssertEqual(app.currentPage, .artistDetail)
        XCTAssertEqual(app.selectedArtistID, "Y")
        app.goBack()
        XCTAssertEqual(app.selectedArtistID, "X")
        app.goBack()
        XCTAssertEqual(app.currentPage, .albumDetail)
        XCTAssertEqual(app.selectedAlbumID, "A")
        app.goBack()
        XCTAssertEqual(app.currentPage, .discover)
        XCTAssertFalse(app.canGoBack)
    }

    // MARK: 辅助进程

    func testHealthProofRequiresToken() {
        // echo -n nonce | openssl dgst -sha256 -hmac token
        let good = Data(#"{"status":"ok","proof":"\#(Self.proof)"}"#.utf8)
        XCTAssertTrue(HelperProcessManager.isValidHealthProof(good, nonce: "nonce", token: "token"))
        XCTAssertFalse(HelperProcessManager.isValidHealthProof(good, nonce: "other", token: "token"))
        XCTAssertFalse(HelperProcessManager.isValidHealthProof(good, nonce: "nonce", token: ""))
        XCTAssertFalse(HelperProcessManager.isValidHealthProof(Data("{}".utf8), nonce: "nonce", token: "token"))
    }
    private static let proof = "7d42e0efff6175e87513ed657d653d6f7574437346e94ac9970393be1baf3e12"

    func testPortProbeDetectsOccupiedPort() throws {
        let port = try XCTUnwrap(HelperProcessManager.pickAvailablePort())
        XCTAssertTrue((21000...29000).contains(port))
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertFalse(HelperProcessManager.canBind(port: port))
    }

    func testUpstreamFailureReasonIsKept() {
        XCTAssertEqual(NeteaseProvider.httpFailureMessage(path: "/x", status: 400, body: ["msg": "参数错误"]), "参数错误")
        XCTAssertEqual(NeteaseProvider.httpFailureMessage(path: "/x", status: 500, body: nil), "HTTP 500")
        XCTAssertNotEqual(NeteaseProvider.httpFailureMessage(path: "/song/like", status: 405, body: ["code": 405]), "HTTP 405")
    }

    func testClientCookieHasNoDuplicateNames() {
        let merged = NeteaseDirectTransport.clientCookie("MUSIC_U=u; os=ios; appver=1", suffix: "; os=pc; appver=2.9.7")
        XCTAssertEqual(merged, "MUSIC_U=u; os=pc; appver=2.9.7")
        XCTAssertEqual(NeteaseDirectTransport.clientCookie(nil, suffix: "; os=pc"), "os=pc")
    }

    // MARK: 进度单独落盘

    func testProgressFileOverridesQueueUntilNextSnapshot() async throws {
        let writer = PersistenceStore.PersistenceWriter()
        var queue = PlayQueue()
        queue.replace(with: [song("a"), song("b")])
        func snapshot(_ time: TimeInterval) -> PersistedQueue {
            PersistedQueue(items: queue.items, currentIndex: 0, mode: .sequential, currentTime: time,
                           volume: 1, isMuted: false, requestedQuality: .standard, playbackRate: 1)
        }
        await writer.persistAndFlush(queue: snapshot(10), recentSongs: nil)
        await writer.schedule(progress: .init(itemID: queue.items[0].id, currentTime: 42))
        await writer.flushNow()
        XCTAssertEqual(PersistenceStore.shared.loadQueue()?.currentTime, 42)
        await writer.schedule(progress: .init(itemID: queue.items[1].id, currentTime: 99))
        await writer.flushNow()
        XCTAssertEqual(PersistenceStore.shared.loadQueue()?.currentTime, 10, "别的曲目的进度不得采用")
        await writer.persistAndFlush(queue: snapshot(50), recentSongs: nil)
        XCTAssertEqual(PersistenceStore.shared.loadQueue()?.currentTime, 50)
    }

    // MARK: 私人 FM

    func testPersonalFMRefillsAtLastSong() async throws {
        let player = PlayerController(connectToSystem: false)
        player.setProvider(ReviewProvider())
        var batch = 0
        let session = PersonalFMSession(player: player, retryDelay: .milliseconds(1)) {
            batch += 1
            if batch == 2 { throw MusicError.networkUnavailable }
            return (0..<3).map { Song(id: "\(batch)-\($0)", title: "t", artists: [], source: .netease) }
        }
        await session.open(contextKey: "k")
        session.play(startAt: 0)
        player.next()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(batch, 1, "没到最后一首不续拉")
        player.next()
        try await wait { player.queue.count == 6 }
        XCTAssertEqual(player.queue.items.map(\.song.id).last, "3-2")

        // 用户改播别的：不再往他的队列里塞歌
        player.play(songs: [song("mine")])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.queue.count, 1)
        XCTAssertEqual(batch, 3)
        player.clearQueue()
    }
}
