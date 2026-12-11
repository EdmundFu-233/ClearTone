import Foundation
import Combine

protocol SocialMessagingProvider: Sendable {
    func fetchNotices(limit: Int) async throws -> [UserNotice]
    func fetchPrivateConversations(limit: Int, offset: Int) async throws -> [PrivateConversation]
    func fetchPrivateMessages(userID: String, limit: Int) async throws -> [PrivateMessage]
    func fetchMyComments(limit: Int) async throws -> [MyComment]
    func fetchNotices(limit: Int, forceRefresh: Bool) async throws -> [UserNotice]
    func fetchPrivateConversations(limit: Int, offset: Int, forceRefresh: Bool) async throws -> [PrivateConversation]
    func fetchPrivateMessages(userID: String, limit: Int, forceRefresh: Bool) async throws -> [PrivateMessage]
    func fetchMyComments(limit: Int, forceRefresh: Bool) async throws -> [MyComment]
}
extension SocialMessagingProvider {
    func fetchNotices(limit: Int, forceRefresh: Bool) async throws -> [UserNotice] {
        try await fetchNotices(limit: limit)
    }
    func fetchPrivateConversations(limit: Int, offset: Int, forceRefresh: Bool) async throws -> [PrivateConversation] {
        try await fetchPrivateConversations(limit: limit, offset: offset)
    }
    func fetchPrivateMessages(userID: String, limit: Int, forceRefresh: Bool) async throws -> [PrivateMessage] {
        try await fetchPrivateMessages(userID: userID, limit: limit)
    }
    func fetchMyComments(limit: Int, forceRefresh: Bool) async throws -> [MyComment] {
        try await fetchMyComments(limit: limit)
    }
}
extension NeteaseProvider: SocialMessagingProvider {}

/// 消息中心：通知 / 私信会话 / 我发出的评论。所有快照都绑定账号上下文。
@MainActor
final class SocialStore: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case notices = "通知"
        case conversations = "私信"
        case myComments = "我的评论"
        var id: String { rawValue }
    }

    @Published private(set) var contextKey: String?
    private let provider: any SocialMessagingProvider

    init(provider: any SocialMessagingProvider = NeteaseProvider.shared) {
        self.provider = provider
    }

    /// 同步建立新的渲染边界；返回前旧账号数据与在途令牌已全部失效。
    func activateContext(_ key: String) {
        guard contextKey != key else { return }
        contextKey = key
        noticeToken = UUID()
        conversationToken = UUID()
        messageToken = UUID()
        myCommentToken = UUID()
        notices = []
        conversations = []
        selectedConversation = nil
        messages = []
        myComments = []
        noticesError = nil
        conversationsError = nil
        messagesError = nil
        myCommentsError = nil
        isLoadingNotices = false
        isLoadingConversations = false
        isLoadingMessages = false
        isLoadingMyComments = false
    }

    // MARK: - 通知
    @Published private(set) var notices: [UserNotice] = []
    @Published private(set) var isLoadingNotices = false
    @Published private(set) var noticesError: String?
    private var noticeToken = UUID()

    func loadNotices(forceRefresh: Bool = false) async {
        let context = contextKey
        let token = UUID()
        noticeToken = token
        isLoadingNotices = notices.isEmpty
        noticesError = nil
        do {
            let loaded = try await provider.fetchNotices(limit: 30, forceRefresh: forceRefresh)
            guard contextKey == context, noticeToken == token, !Task.isCancelled else { return }
            notices = loaded
        } catch {
            guard contextKey == context, noticeToken == token else { return }
            noticesError = error.ctUserMessage
        }
        guard contextKey == context, noticeToken == token else { return }
        isLoadingNotices = false
    }

    // MARK: - 私信列表
    @Published private(set) var conversations: [PrivateConversation] = []
    @Published private(set) var isLoadingConversations = false
    @Published private(set) var conversationsError: String?
    private var conversationToken = UUID()

    func loadConversations(forceRefresh: Bool = false) async {
        let context = contextKey
        let token = UUID()
        conversationToken = token
        isLoadingConversations = conversations.isEmpty
        conversationsError = nil
        do {
            let loaded = try await provider.fetchPrivateConversations(
                limit: 30, offset: 0, forceRefresh: forceRefresh
            )
            guard contextKey == context, conversationToken == token, !Task.isCancelled else { return }
            conversations = loaded
        } catch {
            guard contextKey == context, conversationToken == token else { return }
            conversationsError = error.ctUserMessage
        }
        guard contextKey == context, conversationToken == token else { return }
        isLoadingConversations = false
    }

    // MARK: - 私信详情
    @Published var selectedConversation: PrivateConversation?
    @Published private(set) var messages: [PrivateMessage] = []
    @Published private(set) var isLoadingMessages = false
    @Published private(set) var messagesError: String?
    private var messageToken = UUID()

    func openConversation(_ conversation: PrivateConversation) async {
        let context = contextKey
        selectedConversation = conversation
        messages = []
        messagesError = nil
        let token = UUID()
        messageToken = token
        isLoadingMessages = true
        do {
            let loaded = try await provider.fetchPrivateMessages(
                userID: conversation.userID, limit: 50, forceRefresh: true
            )
            guard contextKey == context, messageToken == token, !Task.isCancelled else { return }
            messages = loaded
            if let index = conversations.firstIndex(where: { $0.id == conversation.id }),
               conversations[index].unreadCount > 0 {
                conversations[index].unreadCount = 0
            }
        } catch {
            guard contextKey == context, messageToken == token else { return }
            messagesError = error.ctUserMessage
        }
        guard contextKey == context, messageToken == token else { return }
        isLoadingMessages = false
    }

    func closeConversation() {
        selectedConversation = nil
        messages = []
        messagesError = nil
        isLoadingMessages = false
        messageToken = UUID()
    }

    // MARK: - 我的评论
    @Published private(set) var myComments: [MyComment] = []
    @Published private(set) var isLoadingMyComments = false
    @Published private(set) var myCommentsError: String?
    private var myCommentToken = UUID()

    func loadMyComments(forceRefresh: Bool = false) async {
        let context = contextKey
        let token = UUID()
        myCommentToken = token
        isLoadingMyComments = myComments.isEmpty
        myCommentsError = nil
        do {
            let loaded = try await provider.fetchMyComments(limit: 30, forceRefresh: forceRefresh)
            guard contextKey == context, myCommentToken == token, !Task.isCancelled else { return }
            myComments = loaded
        } catch {
            guard contextKey == context, myCommentToken == token else { return }
            myCommentsError = error.ctUserMessage
        }
        guard contextKey == context, myCommentToken == token else { return }
        isLoadingMyComments = false
    }
}
