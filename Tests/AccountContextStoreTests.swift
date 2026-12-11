import XCTest
@testable import ClearTone

private actor MessagingContextStub: SocialMessagingProvider {
    var prefix = "A"
    var conversationGate: ManualGate?
    var noticeGate: ManualGate?
    var messageGate: ManualGate?
    var commentGate: ManualGate?
    var failConversations = false
    private(set) var messageRequests = 0

    func setPrefix(_ value: String) { prefix = value }
    func holdConversations(_ gate: ManualGate?) { conversationGate = gate }
    func holdNotices(_ gate: ManualGate?) { noticeGate = gate }
    func holdMessages(_ gate: ManualGate?) { messageGate = gate }
    func holdComments(_ gate: ManualGate?) { commentGate = gate }
    func setFailConversations(_ value: Bool) { failConversations = value }

    func fetchNotices(limit: Int) async throws -> [UserNotice] {
        let gate = noticeGate; noticeGate = nil
        await gate?.wait()
        return [UserNotice(id: "\(prefix)-notice", kind: .comment, time: Date())]
    }

    func fetchPrivateConversations(limit: Int, offset: Int) async throws -> [PrivateConversation] {
        let gate = conversationGate; conversationGate = nil
        await gate?.wait()
        if failConversations { throw MusicError.networkUnavailable }
        return [PrivateConversation(id: "\(prefix)-c", userID: "\(prefix)-u", nickname: prefix, unreadCount: 2)]
    }

    func fetchPrivateMessages(userID: String, limit: Int) async throws -> [PrivateMessage] {
        messageRequests += 1
        let gate = messageGate; messageGate = nil
        await gate?.wait()
        return [PrivateMessage(id: "\(prefix)-m", kind: .text, content: prefix, time: Date(), isOutgoing: false)]
    }

    func fetchMyComments(limit: Int) async throws -> [MyComment] {
        let gate = commentGate; commentGate = nil
        await gate?.wait()
        return []
    }
}

private actor LibraryContextStub: LibrarySubscriptionProvider {
    var prefix = "A"
    var albumGate: ManualGate?
    var unsubscribeGate: ManualGate?
    var failAlbums = false
    private(set) var unsubscribeCalls = 0
    func setPrefix(_ value: String) { prefix = value }
    func holdAlbums(_ gate: ManualGate?) { albumGate = gate }
    func holdUnsubscribe(_ gate: ManualGate?) { unsubscribeGate = gate }
    func setFailAlbums(_ value: Bool) { failAlbums = value }

    func fetchSubscribedAlbums(limit: Int) async throws -> [Album] {
        let gate = albumGate; albumGate = nil
        await gate?.wait()
        if failAlbums { throw MusicError.networkUnavailable }
        return [Album(id: "\(prefix)-album", name: prefix)]
    }
    func fetchSubscribedArtists(limit: Int) async throws -> [Artist] {
        [Artist(id: "\(prefix)-artist", name: prefix)]
    }
    func fetchSubscribedRadios(limit: Int) async throws -> [RadioStation] {
        [RadioStation(id: "\(prefix)-radio", name: prefix)]
    }
    func fetchUserCounts() async throws -> [String: Int] { ["关注歌手": 1] }
    func subscribePlaylist(id: String, subscribe: Bool) async throws {}
    func subscribeAlbum(id: String, subscribe: Bool) async throws {
        unsubscribeCalls += 1
        let gate = unsubscribeGate; unsubscribeGate = nil
        await gate?.wait()
    }
    func subscribeArtist(id: String, subscribe: Bool) async throws {}
    func subscribeRadio(id: String, subscribe: Bool) async throws {}
}

@MainActor
final class AccountContextStoreTests: XCTestCase {
    private func waitUntil(_ condition: @escaping () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    func testMessageDetailFromAIsClearedBeforeBListSucceedsDelaysOrFails() async {
        let provider = MessagingContextStub()
        let store = SocialStore(provider: provider)
        store.activateContext("A")
        await store.loadConversations()
        let conversation = try! XCTUnwrap(store.conversations.first)
        let messageGate = ManualGate()
        await provider.holdMessages(messageGate)
        let oldDetail = Task { await store.openConversation(conversation) }
        let detailStarted = await waitUntil { await provider.messageRequests == 1 }
        XCTAssertTrue(detailStarted)

        for (index, fail) in [false, true].enumerated() {
            let context = index == 0 ? "B" : "C"
            store.activateContext(context)
            XCTAssertNil(store.selectedConversation)
            XCTAssertTrue(store.messages.isEmpty)
            XCTAssertTrue(store.conversations.isEmpty)
            XCTAssertNil(store.messagesError)
            await provider.setPrefix(context)
            await provider.setFailConversations(fail)
            let gate = ManualGate()
            await provider.holdConversations(gate)
            let load = Task { await store.loadConversations() }
            try? await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(store.conversations.isEmpty, "新账号列表延迟/失败时不得回退显示旧私信")
            XCTAssertNil(store.selectedConversation)
            gate.open()
            await load.value
            XCTAssertTrue(store.conversations.allSatisfy { $0.id.hasPrefix("\(context)-") })
            if fail {
                XCTAssertNotNil(store.conversationsError)
            } else {
                XCTAssertEqual(store.conversations.map(\.id), ["B-c"])
                XCTAssertNil(store.conversationsError)
            }
            messageGate.open()
            await oldDetail.value
            XCTAssertTrue(store.messages.isEmpty)
            XCTAssertNil(store.selectedConversation)
        }
    }

    func testOtherTabsLateResponsesCannotCrossContext() async {
        let provider = MessagingContextStub()
        let store = SocialStore(provider: provider)
        store.activateContext("A")
        let noticeGate = ManualGate()
        let commentGate = ManualGate()
        await provider.holdNotices(noticeGate)
        await provider.holdComments(commentGate)
        let notices = Task { await store.loadNotices() }
        let comments = Task { await store.loadMyComments() }
        try? await Task.sleep(for: .milliseconds(20))
        store.activateContext("B")
        noticeGate.open(); commentGate.open()
        await notices.value; await comments.value
        XCTAssertTrue(store.notices.isEmpty)
        XCTAssertTrue(store.myComments.isEmpty)
        XCTAssertNil(store.noticesError)
    }

    func testLibraryContextClearsAllSectionsAndLateUnsubscribeCannotMutateB() async {
        let provider = LibraryContextStub()
        let store = LibraryStore(provider: provider)
        store.activateContext("A", isLoggedIn: true)
        await store.load(isLoggedIn: true)
        XCTAssertEqual(store.albums.map(\.id), ["A-album"])
        XCTAssertEqual(store.artists.map(\.id), ["A-artist"])
        XCTAssertEqual(store.radios.map(\.id), ["A-radio"])

        await provider.setPrefix("B")
        store.activateContext("B", isLoggedIn: true)
        XCTAssertTrue(store.albums.isEmpty)
        XCTAssertTrue(store.artists.isEmpty)
        XCTAssertTrue(store.radios.isEmpty)
        XCTAssertTrue(store.counts.isEmpty)
        XCTAssertTrue(store.failedSections.isEmpty)

        let gate = ManualGate()
        await provider.holdAlbums(gate)
        await provider.setFailAlbums(true)
        let load = Task { await store.load(isLoggedIn: true) }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(store.albums.isEmpty, "B 的专辑延迟/失败时不能显示 A")
        gate.open()
        await load.value
        XCTAssertTrue(store.failedSections.contains(.albums))
        XCTAssertEqual(store.artists.map(\.id), ["B-artist"])
        XCTAssertEqual(store.radios.map(\.id), ["B-radio"])

        let unsubscribeGate = ManualGate()
        await provider.holdUnsubscribe(unsubscribeGate)
        let oldMutation = Task {
            await store.unsubscribe(.album("B-album"), name: "B")
        }
        let mutationStarted = await waitUntil { await provider.unsubscribeCalls == 1 }
        XCTAssertTrue(mutationStarted)
        store.activateContext("C", isLoggedIn: true)
        await provider.setPrefix("C")
        await provider.setFailAlbums(false)
        await store.load(isLoggedIn: true)
        let before = store.albums
        unsubscribeGate.open()
        _ = await oldMutation.value
        XCTAssertEqual(store.albums, before, "B 的迟到取消收藏不得改 C 的列表")
        XCTAssertNil(store.errorMessage)
    }
}
