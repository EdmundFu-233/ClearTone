import XCTest

private actor PlaylistWriteRecorder: PlaylistWritingProvider {
    var created = 0, deleted = 0, renamed = 0, added = 0, removed = 0, subscribed = 0
    func createPlaylist(name: String, isPrivate: Bool) async throws -> Playlist {
        created += 1
        return Playlist(id: "new", name: name, creatorID: "me", source: .netease)
    }
    func deletePlaylist(id: String) async throws { deleted += 1 }
    func updatePlaylistName(id: String, name: String) async throws { renamed += 1 }
    func addSongsToPlaylist(playlistID: String, songIDs: [String]) async throws { added += 1 }
    func removeSongsFromPlaylist(playlistID: String, songIDs: [String]) async throws { removed += 1 }
    func subscribePlaylist(id: String, subscribe: Bool) async throws { subscribed += 1 }
    func clearCache() async {}
}

private actor OwnershipMusicProvider: MusicProvider {
    let identifier = "ownership-stub"
    let displayName = "ownership-stub"
    var playlists: [Playlist]
    var playlistGate: ManualGate?
    var playlistCalls = 0
    init(playlists: [Playlist]) { self.playlists = playlists }
    func holdPlaylists(_ gate: ManualGate?) { playlistGate = gate }
    func fetchQRCodeKey() async throws -> String { "" }
    func fetchQRCodeImage(key: String) async throws -> URL { URL(string: "https://example.invalid")! }
    func checkQRCodeStatus(key: String) async throws -> QRLoginStatus { .expired }
    func logout() async throws {}
    func fetchAccountInfo() async throws -> AccountInfo? { nil }
    func search(query: String, type: SearchType, page: Int, limit: Int) async throws -> SearchResult { SearchResult() }
    func fetchPlaylistDetail(id: String) async throws -> PlaylistDetail {
        PlaylistDetail(playlist: playlists.first { $0.id == id } ?? Playlist(id: id, name: id, source: .netease), tracks: [], totalTrackCount: 0)
    }
    func fetchPlaylistTracks(id: String, page: Int, limit: Int) async throws -> [Song] { [] }
    func fetchAlbumDetail(id: String) async throws -> PlaylistDetail { PlaylistDetail(playlist: Playlist(id: "a", name: "a", source: .netease), tracks: [], totalTrackCount: 0) }
    func fetchArtistDetail(id: String) async throws -> ArtistDetail { ArtistDetail(artist: Artist(id: "a", name: "a"), hotSongs: [], albums: []) }
    func fetchPlayableURL(songID: String, quality: AudioQuality.QualityLevel) async throws -> PlayableURL { throw MusicError.noPlayableURL }
    func fetchLyrics(songID: String) async throws -> LyricResult { LyricResult(lines: [], hasWordTiming: false, isPureMusic: true) }
    func fetchUserPlaylists() async throws -> [Playlist] {
        playlistCalls += 1
        let gate = playlistGate; playlistGate = nil
        await gate?.wait()
        return playlists
    }
    func fetchLikedSongs() async throws -> [Song] { [] }
    func fetchLikedSongIDs() async throws -> [String] { [] }
    func likeSong(id: String, like: Bool) async throws {}
    func fetchRecommendPlaylists() async throws -> [Playlist] { [] }
    func fetchDailyRecommendSongs() async throws -> [Song] { [] }
}

@MainActor
final class PlaylistOwnershipTests: XCTestCase {
    private func waitUntil(_ condition: @escaping () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    func testSubscribedAndCreatorIDsAreParsedFromFixture() throws {
        let data = Data("""
        {"id":7,"name":"收藏来的","trackCount":3,"creator":{"userId":42,"nickname":"别人"},
         "subscribed":true,"specialType":0}
        """.utf8)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let playlist = NeteaseProvider.mapPlaylist(dict)
        XCTAssertEqual(playlist.creatorID, "42")
        XCTAssertTrue(playlist.isSubscribed)
        XCTAssertTrue(playlist.subscriptionStateKnown)
        XCTAssertEqual(playlist.specialType, 0)

        let numeric = NeteaseProvider.mapPlaylist([
            "id": 8, "name": "numeric", "creator": ["userId": 42], "subscribed": 1
        ])
        XCTAssertEqual(numeric.creatorID, "42")
        XCTAssertTrue(numeric.isSubscribed)
    }

    func testLegacyPlaylistCacheWithoutOwnershipFieldsStillDecodes() throws {
        let data = Data("""
        {"id":"old","name":"旧缓存","trackCount":2,"isSubscribed":false,"source":"netease"}
        """.utf8)
        let playlist = try JSONDecoder().decode(Playlist.self, from: data)
        XCTAssertNil(playlist.creatorID)
        XCTAssertFalse(playlist.isSubscribed)
        XCTAssertFalse(playlist.subscriptionStateKnown)
        let caps = PlaylistCapabilities.resolve(
            playlist, currentAccountID: "me", canPerformWrite: true
        )
        XCTAssertFalse(caps.canManage, "旧缓存归属未知必须 fail closed")
    }

    func testCapabilitiesCoverOwnCollectedPublicUnknownGuestAndLiked() {
        func caps(_ playlist: Playlist, account: String? = "me", write: Bool = true) -> PlaylistCapabilities {
            PlaylistCapabilities.resolve(playlist, currentAccountID: account, canPerformWrite: write)
        }
        let own = Playlist(id: "own", name: "own", creatorID: "me", source: .netease)
        let collected = Playlist(id: "sub", name: "sub", creatorID: "other", isSubscribed: true,
                                 subscriptionStateKnown: true, source: .netease)
        let publicList = Playlist(id: "public", name: "public", creatorID: "other",
                                  subscriptionStateKnown: true, source: .netease)
        let unknown = Playlist(id: "unknown", name: "unknown", source: .netease)
        let liked = Playlist(id: "liked", name: "liked", creatorID: "me", specialType: 5, source: .netease)

        XCTAssertTrue(caps(own).canManage)
        XCTAssertFalse(caps(own).canSubscribe)
        XCTAssertFalse(caps(collected).canManage)
        XCTAssertTrue(caps(collected).canUnsubscribe)
        XCTAssertTrue(caps(publicList).canSubscribe)
        XCTAssertFalse(caps(publicList).canManage)
        XCTAssertEqual(caps(unknown), .none)
        XCTAssertEqual(caps(own, account: nil), .none)
        XCTAssertEqual(caps(own, write: false), .none)
        XCTAssertFalse(caps(liked).canManage, "我喜欢的音乐保留特殊行为，不能当普通歌单删除/改名")
    }

    func testOlderUserPlaylistReadCannotUndoSuccessfulRenameInMemoryOrOnDisk() async {
        let own = Playlist(id: "own", name: "旧名字", creatorID: "me", source: .netease)
        let provider = OwnershipMusicProvider(playlists: [own])
        let writer = PlaylistWriteRecorder()
        let state = AppState(provider: provider, playlistWriter: writer)
        state.didLogin(account: AccountInfo(userID: "me", nickname: "me"))
        let initial = await waitUntil { state.userPlaylists.first?.name == "旧名字" && !state.isLoadingUserPlaylists }
        XCTAssertTrue(initial)

        let gate = ManualGate()
        await provider.holdPlaylists(gate)
        let oldRead = Task { await state.loadUserPlaylists() }
        let readStarted = await waitUntil { await provider.playlistCalls >= 2 }
        XCTAssertTrue(readStarted)

        let renamed = await state.renamePlaylist(own, to: "新名字")
        XCTAssertTrue(renamed)
        XCTAssertEqual(state.userPlaylists.first?.name, "新名字")
        gate.open()
        await oldRead.value

        XCTAssertEqual(state.userPlaylists.first?.name, "新名字", "旧读取不得覆盖成功改名")
        XCTAssertEqual(
            PersistenceStore.shared.loadCachedUserPlaylists(owner: "me").first?.name,
            "新名字",
            "内存与磁盘必须保持同一提交顺序"
        )
    }

    func testWriteEntrypointsRejectNonOwnersBeforeCallingProvider() async {
        let own = Playlist(id: "own", name: "own", creatorID: "me", source: .netease)
        let collected = Playlist(id: "sub", name: "sub", creatorID: "other", isSubscribed: true,
                                 subscriptionStateKnown: true, source: .netease)
        let publicList = Playlist(id: "public", name: "public", creatorID: "other",
                                  subscriptionStateKnown: true, source: .netease)
        let unknown = Playlist(id: "unknown", name: "unknown", source: .netease)
        let provider = OwnershipMusicProvider(playlists: [own, collected, publicList, unknown])
        let writer = PlaylistWriteRecorder()
        let state = AppState(provider: provider, playlistWriter: writer)
        state.didLogin(account: AccountInfo(userID: "me", nickname: "me"))
        let loaded = await waitUntil { state.userPlaylists.count == 4 }
        XCTAssertTrue(loaded)

        _ = await state.deletePlaylist(collected)
        _ = await state.renamePlaylist(publicList, to: "x")
        _ = await state.modifyPlaylist(unknown, songIDs: ["s"], add: true)
        _ = await state.deletePlaylist(unknown)
        let rejected = await (writer.deleted, writer.renamed, writer.added)
        XCTAssertEqual(rejected.0, 0)
        XCTAssertEqual(rejected.1, 0)
        XCTAssertEqual(rejected.2, 0)

        let ownDeleted = await state.deletePlaylist(own)
        XCTAssertTrue(ownDeleted)
        let deleted = await writer.deleted
        XCTAssertEqual(deleted, 1)

        let unsubscribed = await state.setPlaylistSubscription(collected, subscribe: false)
        let subscribed = await state.setPlaylistSubscription(publicList, subscribe: true)
        XCTAssertTrue(unsubscribed)
        XCTAssertTrue(subscribed)
        let subscribes = await writer.subscribed
        XCTAssertEqual(subscribes, 2, "收藏他人与公共未收藏是合法操作")
        XCTAssertFalse(state.userPlaylists.contains { $0.id == "sub" })
        XCTAssertTrue(state.userPlaylists.contains { $0.id == "public" && $0.isSubscribed })
    }
}
