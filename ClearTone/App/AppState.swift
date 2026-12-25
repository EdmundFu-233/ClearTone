import Foundation
import Combine
import SwiftUI

/// 全局应用状态。
///
/// 从 `ClearToneApp.swift` 拆出，因为它原本和 macOS 的 AppDelegate 混在一个
/// 文件里，而 iOS 端不需要 AppDelegate（也用不到 NSApplication）。
/// 状态层本身是纯 ObservableObject，两个平台共享。
@MainActor
public class AppState: ObservableObject {
    @Published var currentPage: Page = .discover
    @Published var isNowPlayingExpanded: Bool = false
    @Published var showQueue: Bool = false
    @Published public private(set) var account: AccountInfo?
    @Published public private(set) var isLoggedIn: Bool = false
    @Published var selectedPlaylistID: String?
    /// 当前打开的电台 id
    @Published var selectedRadioID: String?
    /// 当前打开的专辑 id（专辑详情页）
    @Published var selectedAlbumID: String?
    /// 当前打开的歌手 id（歌手详情页）
    @Published var selectedArtistID: String?
    /// 当前查看评论的歌曲（评论页）
    @Published var commentSong: Song?
    @Published var searchQuery = ""
    #if os(macOS)
    let desktopSearch = SearchSession()
    @Published var desktopSearchType: SearchType = .song
    var pendingToolbarSearch: String?
    #endif

    /// 返回栈里的一格：页面 + 当时打开的是哪一个。
    ///
    /// 只存 `Page` 的话，「专辑 A → 歌手 → 专辑 B」返回时看到的仍是专辑 B，
    /// 因为各详情页的 id 是共用的一份。
    private struct NavigationEntry: Equatable {
        var page: Page
        var playlistID: String?
        var radioID: String?
        var albumID: String?
        var artistID: String?
        var commentSong: Song?
    }

    /// 导航历史栈（不含当前页）。详情页是从列表点进来的，
    /// 没有它就无法「返回」—— 之前的版本只有 currentPage，
    /// 进了专辑/歌手/歌单详情就再也回不去列表。
    @Published private var navigationHistory: [NavigationEntry] = []
    var pageHistory: [Page] { navigationHistory.map(\.page) }

    /// 当前页的上一级。侧栏点选**替换**栈（用户是在换栏目，不是往下钻），
    /// 详情页导航**压栈**。
    var canGoBack: Bool { !navigationHistory.isEmpty }

    /// 只记当前页自己用到的那个 id，避免把无关的选中项也还原回去
    private var currentEntry: NavigationEntry {
        var entry = NavigationEntry(page: currentPage)
        switch currentPage {
        case .playlistDetail: entry.playlistID = selectedPlaylistID
        case .radioDetail: entry.radioID = selectedRadioID
        case .albumDetail: entry.albumID = selectedAlbumID
        case .artistDetail: entry.artistID = selectedArtistID
        case .songComments: entry.commentSong = commentSong
        default: break
        }
        return entry
    }

    private func show(_ entry: NavigationEntry) {
        if let id = entry.playlistID { selectedPlaylistID = id }
        if let id = entry.radioID { selectedRadioID = id }
        if let id = entry.albumID { selectedAlbumID = id }
        if let id = entry.artistID { selectedArtistID = id }
        if let song = entry.commentSong { commentSong = song }
        currentPage = entry.page
    }

    func goBack() {
        guard let previous = navigationHistory.popLast() else { return }
        show(previous)
    }

    /// 切换到某个顶级栏目：清空返回栈。
    /// 用户是在「换栏目」而不是「往下钻」，栈不该留着上一个栏目的路径。
    func switchToTopLevel(_ page: Page) {
        navigationHistory.removeAll()
        currentPage = page
    }

    /// 进入详情：压栈，可返回。反复点同一个卡片不重复压栈。
    private func navigate(to entry: NavigationEntry) {
        let current = currentEntry
        guard entry != current else { return }
        navigationHistory.append(current)
        show(entry)
    }

    func openPlaylist(_ id: String) {
        navigate(to: NavigationEntry(page: .playlistDetail, playlistID: id))
    }

    func openRadio(_ id: String) {
        navigate(to: NavigationEntry(page: .radioDetail, radioID: id))
    }

    func openAlbum(_ id: String) {
        navigate(to: NavigationEntry(page: .albumDetail, albumID: id))
    }

    func openArtist(_ id: String) {
        navigate(to: NavigationEntry(page: .artistDetail, artistID: id))
    }

    func openComments(for song: Song) {
        navigate(to: NavigationEntry(page: .songComments, commentSong: song))
    }

    /// 喜欢的歌曲（本地缓存 + 服务端同步）
    @Published public private(set) var likedSongs: [Song] = []
    /// 收藏状态版本号：每次变化自增，驱动依赖视图刷新
    @Published public private(set) var likesVersion: Int = 0

    /// 用户歌单。
    ///
    /// 原先 `SidebarView` 与 `MyMusicView` 各自持有一份并各自读/写同一个
    /// 缓存 key：同一份数据被解码两次、写两次，两处可能显示不同内容
    /// （一方失败回退缓存、一方拿到新数据）。这里作为唯一 owner。
    @Published public private(set) var userPlaylists: [Playlist] = []
    @Published public private(set) var isLoadingUserPlaylists = false
    @Published private(set) var userPlaylistsLoadError: String?
    @Published private(set) var isLoadingLikedSongs = false
    @Published private(set) var likedSongsLoadError: String?
    /// 加载代次：切换账号时旧请求不得写入
    private var userPlaylistsToken = UUID()
    /// 同账号的列表读取也不能覆盖已成功的新建/改名/删除/增删歌曲。
    private var playlistWriteRevision = 0
    /// 会话失效后置位，**写操作**据此禁用（`canPerformWrite`）。
    /// 注意它不再负责弹登录 —— 那件事走 `isLoginPresented`。
    @Published var needsReLogin = false

    /// 登录弹窗。标志放在这里而不是各宿主的 `@State`：
    /// 触发点有三个（工具栏头像、内容区的「扫码登录」、会话失效自动弹），
    /// 而呈现点只有一个（工具栏 `AccountButton`）。原先每个触发点各存一份
    /// `showLogin`，于是「会话失效」那一路只能靠 `AccountButton` 自己的
    /// `onChange` 消费 —— 那个视图一旦不在树里，标志就被静默丢弃，
    /// 用户看到的是所有写操作变灰却没有任何登录提示。
    @Published var isLoginPresented = false

    /// **全量**喜欢歌曲 id，仅用于判断心形状态。
    ///
    /// 必须与 likedSongs 分开维护：likedSongs 是「前若干首」的详情列表，
    /// 早期两者都由 likedSongs 推导，导致 2808 首收藏里只有前 500 首能正确判断
    /// 收藏状态，其余 2308 首永远显示未收藏。
    private var likedIDs: Set<String> = []
    private var hasLoadedLikes = false
    /// 详情列表是否加载完成。与 `hasLoadedLikes`（id 集合，心形状态）分开：
    /// id 到位但详情失败时，心形已经可用，详情列表还得能重试 ——
    /// 早期共用一个标志，`fetchLikedSongs` 一次失败就让详情列表整场会话不再刷新。
    private var hasLoadedLikedSongs = false
    private var likedWriteRevision = 0
    private var likedLoadToken = UUID()
    /// 收藏加载被一次心形点击打断（结果作废或根本没发出去），写完后要补拉一次
    private var likedReloadPending = false
    private let provider: MusicProvider
    private let playlistWriter: any PlaylistWritingProvider
    /// 会话闸门与账号缓存的复位。这两个是**网易云专属**的内存副作用，
    /// 不放进 `MusicProvider`：一是本地/桩实现根本没这两样东西，
    /// 二是同名要求会和 `NeteaseProvider` 自己的 actor-isolated 方法抢名字 ——
    /// actor 内部原本同步的 `clearCache()` 会被解析成 async 版本而编译失败。
    /// 它们都离线安全（只动内存字典与计数器），单测里跑真的也无妨。
    private let sessionOwner: NeteaseProvider
    private var sessionExpiryObserver: NSObjectProtocol?

    /// 账号或会话代次变化都要刷新页面；两个已登录账号不能共用同一个标识。
    public var dataContextKey: String { "\(isLoggedIn)-\(account?.userID ?? "guest")-\(accountGeneration)" }

    /// - Parameter provider: 注入点。生产用 `NeteaseProvider.shared`；单测用桩 ——
    ///   「登录之后到底有没有去拉喜欢的音乐和用户歌单」这条曾经只在 iOS 实机上才看得出来。
    public init(
        provider: MusicProvider = NeteaseProvider.shared,
        sessionOwner: NeteaseProvider? = nil,
        playlistWriter: (any PlaylistWritingProvider)? = nil
    ) {
        self.provider = provider
        self.playlistWriter = playlistWriter ?? NeteaseProvider.shared
        self.sessionOwner = sessionOwner ?? (provider as? NeteaseProvider) ?? NeteaseProvider.shared
        // 磁盘缓存的读取不在这里做：@StateObject 的初值在首帧前求值，
        // 上千首 likedSongs 的 JSON 解码会造成启动停顿。改由 restoreLoginState()
        // 在 onAppear 后异步填充（那里本来就有一处相同的读取，顺手合并）。
        // 任意请求触发会话失效时，统一清理登录态并提示重新登录
        sessionExpiryObserver = NotificationCenter.default.addObserver(
            forName: .clearToneSessionExpired, object: nil, queue: .main
        ) { [weak self] notification in
            guard let notice = notification.object as? SessionExpiryGuard.ExpiryNotice else { return }
            Task { @MainActor in self?.handleSessionExpired(notice) }
        }
    }

    private func handleSessionExpired(_ notice: SessionExpiryGuard.ExpiryNotice) {
        guard isLoggedIn || account != nil,
              account?.userID == notice.accountID,
              let cookie = try? NeteaseProvider.loadLoginCookie(),
              NeteaseProvider.sessionFingerprint(cookie: cookie) == notice.cookieFingerprint else {
            // 探针完成后、通知投递前已经换号或换 Cookie：旧结果无权退出新会话。
            return
        }
        CTLog.security.warning("登录状态已失效，请重新登录")
        // **只清身份，不清用户数据。** 早期这里传的是 clearLikedCache: true，
        // 于是「网易云一次风控拒绝 → 弹扫码」会把本地红心（2808 首）与
        // 歌单缓存一起删掉。用户重新扫码后这些数据要重新拉几百个请求。
        // 真掉线也不该删 —— 缓存只是「可能过期」，重新登录后会被覆盖。
        clearSession(clearLikedCache: false)
        needsReLogin = true
        isLoginPresented = true
    }

    // MARK: - 登录态

    /// 启动时恢复登录态：有 cookie 时先用缓存立即恢复，再后台校验
    func restoreLoginState() async {
        guard !isLoggedIn else { return }
        // 磁盘缓存统一在这里读一次：原先 init 与此处各读一遍（重复解码上千首 likedSongs）
        if account == nil {
            account = PersistenceStore.shared.loadCachedAccount()
        }
        // 缓存账号里就有 isVIP，先用它把音质解析对。
        // 否则冷启动的第一首歌会按「非 VIP → 极高」拉流，
        // 等 /user/account 回来再切成无损，用户听到的是先差后好的一小段。
        PlayerController.shared.setAccountIsVIP(account?.isVIP ?? false)
        // 种子数据必须有归属：磁盘缓存按账号隔离存放（见 PersistenceStore），
        // 没有缓存账号时宁可空着等 /user/account 回来 —— 上一版读的是全局键，
        // 会话失效后另一账号冷启动会把前一个账号的收藏当自己的渲染出来。
        if likedSongs.isEmpty, let owner = account?.userID {
            let cachedSongs = PersistenceStore.shared.loadCachedLikedSongs(owner: owner)
            // 全量 id 缓存与详情列表分开存；缺 id 时从列表推导会漏掉未展开的收藏
            let cachedIDs = PersistenceStore.shared.loadCachedLikedSongIDs(owner: owner)
            applyLikedSongs(cachedSongs, ids: cachedIDs.isEmpty ? nil : cachedIDs)
        }

        let cookie = try? NeteaseProvider.loadLoginCookie()
        guard let cookie, !cookie.isEmpty else {
            // 无 cookie：清理可能残留的缓存登录态
            clearSession(clearLikedCache: false)
            return
        }

        if account != nil {
            isLoggedIn = true
        }

        // 代次快照：`fetchAccountInfo` 在途期间用户可能退出登录、换号，
        // 或会话失效。迟到的响应不得把旧身份写回来（曾经会把刚登录的 B
        // 覆盖成 A；若 A 的 cookie 已死还会走 else 分支把 B 的会话清掉）。
        let generation = accountGeneration
        do {
            if let info = try await provider.fetchAccountInfo() {
                guard generation == accountGeneration else { return }
                applyAccount(info)
            } else {
                guard generation == accountGeneration else { return }
                clearSession(clearLikedCache: true)
                return
            }
        } catch {
            // 网络失败时保留缓存登录态供离线使用；无缓存则视为未登录
            CTLog.security.warning("恢复登录态失败: \(CTLog.sanitize(error.localizedDescription))")
            if account == nil { isLoggedIn = false }
        }

        if isLoggedIn {
            // 与 `didLogin` 对齐：冷启动也要把用户歌单拉上。
            // 「添加到歌单」子菜单（`IOSRootView` 的行菜单）读的是 `userPlaylists`，
            // 而加载点原先挂在资料库 tab 的 `.task` 上 —— 冷启动后不点资料库就直接用它，
            // 菜单恒为空、且没有任何 loading 提示。
            await loadLikedSongs(force: true)
            await loadUserPlaylists()
        }
    }

    /// 登录成功（供登录流程调用）
    func didLogin(account info: AccountInfo) {
        applyAccount(info)
        // 串起来跑，不能各开各的 Task：
        // ① 必须先 `clearCache()` 再拉数据，否则上一个账号的响应缓存会被这次加载命中；
        // ② 资料库（喜欢的音乐 + 用户歌单）原先只有**冷启动**的 `restoreLoginState`
        //    和 macOS 侧 `LoginView` 里的那句 `await loadLikedSongs` 会拉 ——
        //    应用内登录（扫码 / Cookie）在 iOS 上什么都不加载。于是「喜欢的音乐」
        //    显示 0 首、全站红心全是未收藏，「添加到歌单」子菜单在点开资料库 tab
        //    之前恒为空（读取点在 `IOSRootView` 的菜单里，加载点却挂在资料库 tab 上）。
        //    放进这里一处覆盖两个平台，视图一行都不用加。
        Task {
            await sessionOwner.clearCache()
            await sessionOwner.resetSessionGuard()
            await loadLikedSongs(force: true)
            await loadUserPlaylists()
        }
    }

    /// 退出登录：清除服务端会话与本地缓存
    func performLogout() async {
        try? await provider.logout()
        await sessionOwner.clearCache()
        clearSession(clearLikedCache: true)
    }

    private func applyAccount(_ info: AccountInfo) {
        // 身份真的变了才递增代次。
        //
        // 冷启动「先用磁盘缓存把账号立起来，再由 /user/account 确认同一个人」
        // 不是账号变化：原先无条件递增，`dataContextKey` 随之改变，
        // iOS 上正在浏览的快照页（「喜欢的音乐」「最近播放」）会被自己
        // 的 onChange 关掉，各页 `.task(id: dataContextKey)` 也白白重启一轮。
        let identityChanged = account?.userID != info.userID
        account = info
        isLoggedIn = true
        if identityChanged { resetAccountLibrary() }
        // 会话失效后重新登录成功，必须把 `needsReLogin` 放下来。
        //
        // `handleSessionExpired` 会置位它来禁用写操作，但**没有任何地方复位**：
        // 用户重新登录（`didLogin` → `applyAccount`）后 `isLoggedIn` 已经是 true，
        // 而 `canPerformWrite` 仍是 `true && !true == false`。于是 iOS 上点心形
        // 走的是「未登录」分支 —— 每次都把登录弹窗再弹一遍，看起来像点了没反应；
        // 「添加到歌单」子菜单也整块消失。重启 App 才会好，所以真机上极难定位。
        needsReLogin = false
        // 音质偏好为「自动」时，实际档位按 VIP 解析（VIP → 无损）。
        // 必须在这里同步：账号是**异步**确认的，比 PlayerController.init 晚，
        // 只在 init 里解析的话，登录后永远停在「极高」。
        PlayerController.shared.setAccountIsVIP(info.isVIP)
        // **每次确认账号都要回写 userID**，不只是在扫码成功时。
        //
        // `/likelist`、`/user/playlist`、`/album/sublist`、`/artist/sublist`、
        // `/user/record`、`/msg/comments` 全都靠它拼 uid。
        // 早期只有 LoginView 在扫码成功后写一次，于是：
        // 恢复登录态的路径（restoreLoginState → applyAccount）从不刷新，
        // 一旦存的值过期或写错（比如早期版本从别的字段取值），
        // 这 6 个接口会**静默**返回空 / 报错，而界面上看不出是 uid 的问题
        // （实测就踩到过：存的是 501，真实是 86080189，
        //   /user/record 直接 502、/msg/comments 报「userId 与当前登录用户不匹配」）。
        try? KeychainStore.shared.save(info.userID, for: .neteaseUserID)
        PersistenceStore.shared.saveCachedAccount(info)
    }

    private func clearSession(clearLikedCache: Bool) {
        // 退登要清的是**这个账号**的磁盘缓存；`account` 马上就被清掉，先留一份归属
        let owner = account?.userID
        account = nil
        isLoggedIn = false
        // 冷却是**按账号**的：退登后新账号不该继承上一个账号的限流倒计时
        likeWriteCooldownUntil = nil
        likesWriteError = nil
        likeRequestsInFlight.removeAll()
        // 掉登录 = 不是 VIP 了，「自动」档位要跟着回落。
        // 不复位的话退登后仍在按无损请求，白白拿 403。
        PlayerController.shared.setAccountIsVIP(false)
        resetAccountLibrary()
        // 注意这里**不动 pageHistory**：掉线与「用户在哪一页」无关，
        // 重置导航栈会把用户从详情页里踹出来，重新登录后还要再点回去。
        PersistenceStore.shared.clearCachedAccount()
        if clearLikedCache, let owner {
            PersistenceStore.shared.clearCachedLikedSongs(owner: owner)
            PersistenceStore.shared.clearCachedUserPlaylists(owner: owner)
        }
    }

    private func resetAccountLibrary() {
        accountGeneration += 1
        likedLoadToken = UUID()
        userPlaylistsToken = UUID()
        playlistWriteRevision &+= 1
        hasLoadedLikes = false
        hasLoadedLikedSongs = false
        likedReloadPending = false
        likedIDs = []
        likedSongs = []
        likesVersion += 1
        isLoadingLikedSongs = false
        likedSongsLoadError = nil
        userPlaylists = []
        isLoadingUserPlaylists = false
        userPlaylistsLoadError = nil
        likeWriteCooldownUntil = nil
        likesWriteError = nil
        likeRequestsInFlight.removeAll()
    }

    // MARK: - 用户数据磁盘缓存（账号维度）

    /// 当前账号的缓存归属。账号未定时返回 nil —— 此时读写用户数据缓存
    /// 都会串号，一律跳过（磁盘上的键按 owner 隔离，见 `PersistenceStore`）。
    private var cacheOwnerID: String? { account?.userID }

    /// 把内存里的用户歌单按当前账号落盘。写版本同时推进，使任何更早发出的
    /// 列表读取在返回后都不能覆盖这次成功写操作。
    private func persistUserPlaylistsCache() {
        playlistWriteRevision &+= 1
        guard let owner = cacheOwnerID else { return }
        PersistenceStore.shared.saveCachedUserPlaylists(userPlaylists, owner: owner)
    }

    /// 把内存里的收藏（id 集合 + 详情列表）按当前账号落盘
    private func persistLikedCache() {
        guard let owner = cacheOwnerID else { return }
        // 完整数据还没到手时内存里只有残缺的一部分，写下去会盖掉磁盘上的好数据
        if hasLoadedLikes {
            PersistenceStore.shared.saveCachedLikedSongIDs(Array(likedIDs), owner: owner)
        }
        if hasLoadedLikedSongs {
            PersistenceStore.shared.saveCachedLikedSongs(likedSongs, owner: owner)
        }
    }

    // MARK: - 社交能力入口

    /// 在线社交能力。只有真实网易云 Provider 有；本地 Provider 没有。
    var social: NeteaseProvider { NeteaseProvider.shared }

    /// 写操作是否可用（未登录 / 会话失效一律不可用）
    var canPerformWrite: Bool { isLoggedIn && !needsReLogin }

    func playlistCapabilities(for playlist: Playlist) -> PlaylistCapabilities {
        PlaylistCapabilities.resolve(
            playlist,
            currentAccountID: account?.userID,
            canPerformWrite: canPerformWrite,
            userListEntry: userPlaylists.first { $0.id == playlist.id }
        )
    }

    func canManagePlaylist(_ playlist: Playlist) -> Bool {
        playlistCapabilities(for: playlist).canManage
    }

    /// 「添加到歌单」只能看到真正可写的自建歌单。收藏来的歌单即便出现在
    /// 用户列表中也不能作为目标。
    var writableUserPlaylists: [Playlist] {
        userPlaylists.filter { playlistCapabilities(for: $0).canManage }
    }

    // MARK: - 歌单写操作

    /// 新建歌单，成功后插入列表头部并打开它
    @discardableResult
    func createPlaylist(name: String, isPrivate: Bool) async -> Playlist? {
        guard canPerformWrite else { return nil }
        let generation = accountGeneration
        do {
            var created = try await playlistWriter.createPlaylist(name: name, isPrivate: isPrivate)
            // 请求在途期间退出/换号：不得把上一个账号的歌单插进新账号的列表
            // 并落盘（否则 B 会看到 A 的「Road Trip」，重启也还在）。
            guard generation == accountGeneration else { return nil }
            // 创建接口缺 creator 时，这次操作本身已证明归属当前账号。
            if created.creatorID == nil { created.creatorID = account?.userID }
            userPlaylists.insert(created, at: 0)
            persistUserPlaylistsCache()
            return created
        } catch {
            guard generation == accountGeneration else { return nil }
            CTLog.general.error("创建歌单失败: \(CTLog.sanitize(error.localizedDescription))")
            lastWriteError = error.ctUserMessage
            return nil
        }
    }

    /// 删除歌单（仅限自己创建的）
    func deletePlaylist(_ playlist: Playlist) async -> Bool {
        guard canManagePlaylist(playlist) else { return false }
        let generation = accountGeneration
        do {
            try await playlistWriter.deletePlaylist(id: playlist.id)
            // 服务端删除已完成；本地列表属于另一个账号时不动它
            guard generation == accountGeneration else { return true }
            userPlaylists.removeAll { $0.id == playlist.id }
            persistUserPlaylistsCache()
            // 正在看被删的歌单就退回列表
            navigationHistory.removeAll { $0.page == .playlistDetail && $0.playlistID == playlist.id }
            if selectedPlaylistID == playlist.id { currentPage = .myMusic }
            return true
        } catch {
            guard generation == accountGeneration else { return false }
            CTLog.general.error("删除歌单失败: \(CTLog.sanitize(error.localizedDescription))")
            lastWriteError = error.ctUserMessage
            return false
        }
    }

    func renamePlaylist(_ playlist: Playlist, to name: String) async -> Bool {
        guard canManagePlaylist(playlist) else { return false }
        let generation = accountGeneration
        do {
            try await playlistWriter.updatePlaylistName(id: playlist.id, name: name)
            guard generation == accountGeneration else { return true }
            if let index = userPlaylists.firstIndex(where: { $0.id == playlist.id }) {
                userPlaylists[index].name = name
            }
            persistUserPlaylistsCache()
            return true
        } catch {
            guard generation == accountGeneration else { return false }
            CTLog.general.error("重命名歌单失败: \(CTLog.sanitize(error.localizedDescription))")
            lastWriteError = error.ctUserMessage
            return false
        }
    }

    /// 加歌到歌单 / 从歌单移除
    ///
    /// 成功后必须让歌单曲目缓存失效，否则用户会看到「加了但歌单没变」
    /// —— `PlaylistDetailView` 优先读 `cachedPlaylistTracks`。
    func modifyPlaylist(_ playlist: Playlist, songIDs: [String], add: Bool) async -> Bool {
        guard canManagePlaylist(playlist), !songIDs.isEmpty else { return false }
        let generation = accountGeneration
        do {
            if add {
                try await playlistWriter.addSongsToPlaylist(playlistID: playlist.id, songIDs: songIDs)
            } else {
                try await playlistWriter.removeSongsFromPlaylist(playlistID: playlist.id, songIDs: songIDs)
            }
            // 在途期间退出/换号：旧账号的写不能清掉新账号响应缓存或列表。
            guard generation == accountGeneration else { return true }
            await playlistWriter.clearCache()
            if let index = userPlaylists.firstIndex(where: { $0.id == playlist.id }) {
                userPlaylists[index].trackCount = max(0, userPlaylists[index].trackCount + (add ? songIDs.count : -songIDs.count))
            }
            // 目标不在当前列表时也要推进写版本，否则旧读取可覆盖这次成功写。
            persistUserPlaylistsCache()
            return true
        } catch {
            guard generation == accountGeneration else { return false }
            CTLog.general.error("\(add ? "添加" : "移除")歌曲失败: \(CTLog.sanitize(error.localizedDescription))")
            lastWriteError = error.ctUserMessage
            return false
        }
    }

    /// 收藏 / 取消收藏歌单。成功后同步用户歌单列表与磁盘缓存，供卡片、
    /// 详情菜单和「添加到歌单」目标共用同一份状态。
    @discardableResult
    func setPlaylistSubscription(_ playlist: Playlist, subscribe: Bool) async -> Bool {
        guard canPerformWrite else { return false }
        let capabilities = playlistCapabilities(for: playlist)
        guard subscribe ? capabilities.canSubscribe : capabilities.canUnsubscribe else { return false }
        let generation = accountGeneration
        do {
            try await playlistWriter.subscribePlaylist(id: playlist.id, subscribe: subscribe)
            guard generation == accountGeneration else { return true }
            if subscribe {
                if let index = userPlaylists.firstIndex(where: { $0.id == playlist.id }) {
                    userPlaylists[index].isSubscribed = true
                } else {
                    var added = playlist
                    added.isSubscribed = true
                    userPlaylists.append(added)
                }
            } else {
                userPlaylists.removeAll { $0.id == playlist.id }
            }
            persistUserPlaylistsCache()
            return true
        } catch {
            guard generation == accountGeneration else { return false }
            CTLog.general.error("歌单收藏操作失败: \(CTLog.sanitize(error.localizedDescription))")
            lastWriteError = error.ctUserMessage
            return false
        }
    }

    /// 最近一次写操作的错误信息，供 UI 展示
    @Published var lastWriteError: String?
    func clearWriteError() { lastWriteError = nil }

    /// 把任意错误转成写操作提示。
    ///
    /// 视图层原先只有 `createPlaylist` / `deletePlaylist` 那几条路径会设
    /// `lastWriteError`，其余写操作失败只进日志 —— 界面上一点反馈都没有。
    /// 详情页（歌手关注、评论点赞…）现在统一走这里。
    func publishWriteError(_ error: Error) {
        CTLog.general.error("写操作失败: \(CTLog.sanitize(error.localizedDescription))")
        lastWriteError = error.ctUserMessage
    }

    // MARK: - 收藏

    func isLiked(_ songID: String) -> Bool { likedIDs.contains(songID) }

    func loadLikedSongs(force: Bool = false) async {
        guard isLoggedIn, !isLoadingLikedSongs else { return }
        if hasLoadedLikes && hasLoadedLikedSongs && !force { return }
        guard likeRequestsInFlight.isEmpty else {
            likedReloadPending = true
            return
        }
        likedReloadPending = false
        await performLikedSongsLoad(force: force)
        await reloadLikedSongsIfNeeded()
    }

    /// 加载期间用户点过心形时，那次响应已被丢弃；写请求都结束后重新拉一次。
    private func reloadLikedSongsIfNeeded() async {
        guard likedReloadPending, likeRequestsInFlight.isEmpty, !isLoadingLikedSongs,
              !Task.isCancelled else { return }
        await loadLikedSongs(force: true)
    }

    private func performLikedSongsLoad(force: Bool) async {
        let writeRevision = likedWriteRevision
        let loadToken = UUID()
        likedLoadToken = loadToken
        isLoadingLikedSongs = true
        likedSongsLoadError = nil
        defer {
            if likedLoadToken == loadToken {
                isLoadingLikedSongs = false
                if writeRevision != likedWriteRevision { likedReloadPending = true }
            }
        }
        // 账号代次：切换账号/退出会自增。await 之后必须比对，
        // 否则「A 账号请求在途 → 退出 → B 账号登录 → A 的响应回来」
        // 会把 A 的收藏写进 B 的界面，并污染磁盘缓存。
        let generation = accountGeneration
        let dataContext = dataContextKey
        // 磁盘缓存按账号隔离读写；账号未定时只走内存
        let owner = cacheOwnerID
        do {
            let netease = provider as? NeteaseProvider
            // 先取全量 id（约 60KB）—— 心形状态靠它判断，必须完整
            let ids: [String]
            if force, let netease {
                ids = try await netease.fetchLikedSongIDs(forceRefresh: true)
            } else {
                ids = try await provider.fetchLikedSongIDs()
            }
            guard generation == accountGeneration, dataContext == dataContextKey,
                  loadToken == likedLoadToken, writeRevision == likedWriteRevision,
                  !Task.isCancelled else { return }
            let previous = likedSongs.isEmpty
                ? owner.map { PersistenceStore.shared.loadCachedLikedSongs(owner: $0) } ?? []
                : likedSongs
            applyLikedSongs(previous, ids: ids)
            if let owner { PersistenceStore.shared.saveCachedLikedSongIDs(ids, owner: owner) }
            hasLoadedLikes = true

            // 详情列表随后加载，不阻塞心形状态；复用刚取得的 id 且刷新时越过两层缓存。
            let songs: [Song]
            if force, let netease {
                songs = try await netease.fetchLikedSongs(ids: ids, forceRefresh: true)
            } else {
                songs = try await provider.fetchLikedSongs()
            }
            guard generation == accountGeneration, dataContext == dataContextKey,
                  loadToken == likedLoadToken, writeRevision == likedWriteRevision,
                  !Task.isCancelled else { return }
            applyLikedSongs(songs, ids: ids)
            if let owner { PersistenceStore.shared.saveCachedLikedSongs(songs, owner: owner) }
            hasLoadedLikedSongs = true
        } catch {
            guard generation == accountGeneration, loadToken == likedLoadToken,
                  writeRevision == likedWriteRevision, !Task.isCancelled else { return }
            likedSongsLoadError = error.ctUserMessage
            CTLog.general.error("加载喜欢的歌曲失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }

    /// 账号代次计数器。任何会改变「当前是谁」的操作都要让它自增。
    private var accountGeneration = 0
    /// 当前账号代次的快照
    var currentAccountGeneration: Int { accountGeneration }

    /// 加载用户歌单（侧栏与「我的音乐」共用这一个数据源）。
    ///
    /// 先用本地缓存立即填充避免空白，再拉网络。带代次令牌，
    /// 切换账号后旧请求返回会被丢弃，不会串号。
    func loadUserPlaylists(forceRefresh: Bool = false) async {
        guard isLoggedIn, !isLoadingUserPlaylists else { return }
        let token = UUID()
        userPlaylistsToken = token
        let generation = accountGeneration
        let dataContext = dataContextKey
        let writeRevision = playlistWriteRevision
        let owner = cacheOwnerID
        if userPlaylists.isEmpty, let owner {
            userPlaylists = PersistenceStore.shared.loadCachedUserPlaylists(owner: owner)
        }
        isLoadingUserPlaylists = true
        userPlaylistsLoadError = nil
        defer { if userPlaylistsToken == token { isLoadingUserPlaylists = false } }
        do {
            let loaded: [Playlist]
            if forceRefresh, let netease = provider as? NeteaseProvider {
                loaded = try await netease.fetchUserPlaylists(forceRefresh: true)
            } else {
                loaded = try await provider.fetchUserPlaylists()
            }
            guard userPlaylistsToken == token, generation == accountGeneration,
                  dataContext == dataContextKey, writeRevision == playlistWriteRevision,
                  !Task.isCancelled else { return }
            userPlaylists = loaded
            if let owner {
                PersistenceStore.shared.saveCachedUserPlaylists(loaded, owner: owner)
            }
        } catch {
            guard userPlaylistsToken == token, generation == accountGeneration,
                  dataContext == dataContextKey, writeRevision == playlistWriteRevision,
                  !Task.isCancelled else { return }
            userPlaylistsLoadError = error.ctUserMessage
            CTLog.general.error("加载歌单失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }

    /// 切换收藏状态（乐观更新，失败回滚）。返回切换后的状态。
    ///
    /// 关键：收藏状态只增删**单个 id**，绝不能拿 likedSongs 重建 likedIDs。
    /// 早期版本用 `applyLikedSongs(optimistic)` 顺带重建 likedIDs，
    /// 而 likedSongs 只是一份详情列表，重建会把 likedIDs 压缩成列表的规模 ——
    /// 用户有 2808 首收藏时 likedIDs 只剩几百项，于是排在列表之外的歌
    /// 点心形「看起来没反应」，因为下一次 isLiked 仍然返回 false。
    ///
    /// ## 为什么要有在途锁与冷却
    ///
    /// 这两条不是锦上添花，而是**防止把风控越点越死**的护栏。
    ///
    /// 实测：账号一旦触发网易云的写接口限流，所有写接口会一起挂 ——
    /// `/like` 回 `524 当前环境异常`，连 `/playlist/subscribe` 都回
    /// `405 操作过于频繁`（同一个账号、同一时刻、读接口全 200）。
    /// 而原实现对心形点击**没有任何在途保护**：一次点击一个 Task，
    /// 连点 10 次就是 10 个并发写请求，每次失败都让限流窗口**继续延长**。
    ///
    /// 所以：同一首歌有请求在途时直接忽略连点；遇到 405/524 这类
    /// 「服务端让我们别再试」的拒绝时进入冷却，期间连点击都不发出去。
    @discardableResult
    func toggleLike(_ song: Song) async -> Bool {
        guard song.source == .netease, isLoggedIn else { return false }
        // 冷却中：连请求都不发。用户看到的仍是心形，但 tooltip 说明为什么点不动。
        guard !isLikeWriteCoolingDown else { return likedIDs.contains(song.id) }
        // 在途：忽略连点，否则一次误操作会并发发好几个写请求
        guard !likeRequestsInFlight.contains(song.id) else { return likedIDs.contains(song.id) }
        let generation = accountGeneration
        likeRequestsInFlight.insert(song.id)
        likedWriteRevision += 1
        defer {
            if generation == accountGeneration {
                likeRequestsInFlight.remove(song.id)
                likedWriteRevision += 1
                if likedReloadPending { Task { await reloadLikedSongsIfNeeded() } }
            }
        }

        let wasLiked = likedIDs.contains(song.id)

        // 乐观更新：状态集合增删单首，列表同步增删该曲
        updateLikedID(song.id, isLiked: !wasLiked)
        var optimistic = likedSongs.filter { $0.id != song.id }
        if !wasLiked { optimistic.insert(song, at: 0) }
        likedSongs = optimistic

        do {
            try await provider.likeSong(id: song.id, like: !wasLiked)
            guard generation == accountGeneration else { return wasLiked }
            persistLikedCache()
            likesWriteError = nil
            return !wasLiked
        } catch {
            guard generation == accountGeneration else { return wasLiked }
            CTLog.general.error("收藏操作失败: \(CTLog.sanitize(error.localizedDescription))")
            // 只回滚**这一首**。早期把整份 likedIDs/likedSongs 快照下来、失败时整体
            // 还原：用户很快点了两个心形时，A 失败会把 B 已经成功的收藏一起抹掉，
            // 并把旧值写回磁盘 —— 服务端认为 B 已收藏，本地却显示未收藏。
            updateLikedID(song.id, isLiked: wasLiked)
            var reverted = likedSongs.filter { $0.id != song.id }
            if wasLiked { reverted.insert(song, at: 0) }
            likedSongs = reverted
            persistLikedCache()
            // 失败必须让用户看见。原来只写日志，界面表现是「心形弹回去、
            // 什么都不说」，用户只会以为 App 卡了。
            lastWriteError = error.ctUserMessage
            if Self.isWriteThrottled(error) {
                // 服务端明说「别再试」（405/524）。进入冷却，
                // 否则用户的下一次点击又是一次被拒的写请求，只会让窗口更长。
                enterLikeWriteCooldown(for: error)
            }
            return wasLiked
        }
    }

    // MARK: - 收藏写操作的限流护栏

    /// 正在发请求的歌曲。用来挡住连点。
    private var likeRequestsInFlight: Set<String> = []
    /// 冷却截止时间。服务端说「操作过于频繁」之后的这段时间内不再发写请求。
    private var likeWriteCooldownUntil: Date?
    /// 收藏失败的原因（供心形 tooltip 解释「为什么点不动」）
    @Published private(set) var likesWriteError: String?

    /// 冷却时长（秒）。取 30 是权衡：太短用户会觉得「还是不行」而继续点
    /// （更糟），太长则一次偶发失败要干等。30 秒足以让多数限流窗口过去，
    /// 也短到不会让人以为 App 坏了。
    ///
    /// 非 private：`NeteaseProvider.likeFailureMessage` 要在提示文案里引用它，
    /// 免得「提示里写 30 秒」与「实际冷却 30 秒」分家。
    ///
    /// `nonisolated`：这是个纯常量，而 `AppState` 整体是 `@MainActor` 的，
    /// provider 那边是 `nonisolated static` 函数 —— 不加这个修饰符
    /// 编译器会拒绝跨隔离引用（哪怕它只是只读 Int）。
    nonisolated static let likeWriteCooldownSeconds: Int = 30
    private static let likeWriteCooldown: TimeInterval = TimeInterval(likeWriteCooldownSeconds)

    /// 冷却剩余秒数（UI 用；0 表示不在冷却中）
    var likeCooldownRemaining: Int {
        guard let until = likeWriteCooldownUntil else { return 0 }
        let remaining = until.timeIntervalSinceNow
        return remaining > 0 ? Int(remaining.rounded(.up)) : 0
    }

    var isLikeWriteCoolingDown: Bool { likeCooldownRemaining > 0 }

    private func enterLikeWriteCooldown(for error: Error) {
        likeWriteCooldownUntil = Date().addingTimeInterval(Self.likeWriteCooldown)
        likesWriteError = (error as? MusicError)?.ctUserMessage ?? error.ctUserMessage
    }

    /// 判断这是不是「服务端让我们别再试」这类拒绝。
    ///
    /// 405 = 操作过于频繁，524 = 当前环境异常（风控）。两者都是
    /// **限流**而非「请求写错了」—— 重试只会延长窗口，所以要冷却。
    /// 其余错误（如 404 歌曲不存在）重试是有意义的，不该冷却。
    static func isWriteThrottled(_ error: Error) -> Bool {
        guard let musicError = error as? MusicError else { return false }
        switch musicError {
        case .apiError(let code, _):
            return code == 405 || code == 524
        case .rateLimited:
            return true
        default:
            return false
        }
    }

    /// 应用完整收藏数据：id 集合与详情列表一起更新
    private func applyLikedSongs(_ songs: [Song], ids: [String]? = nil) {
        likedSongs = songs
        // 传入了权威 id 就用它；否则从当前列表推导（仅用于本地缓存这种
        // 「只有列表没有 id」的场景）
        likedIDs = ids.map(Set.init) ?? Set(songs.map(\.id))
        likesVersion += 1
    }

    /// 单独更新收藏状态集合（列表不变），用于增删单首的场景
    private func updateLikedID(_ songID: String, isLiked: Bool) {
        if isLiked {
            likedIDs.insert(songID)
        } else {
            likedIDs.remove(songID)
        }
        likesVersion += 1
    }

    public enum Page: String, CaseIterable, Sendable {
        case discover = "发现音乐"
        case search = "搜索"
        case topList = "排行榜"
        case radio = "电台"
        case personalFM = "私人FM"
        case myMusic = "我的音乐"
        case liked = "喜欢的音乐"
        case local = "本地音乐"
        case recent = "最近播放"
        case messages = "消息"
        case profile = "我的"
        case playlistDetail = "歌单详情"
        case radioDetail = "电台详情"
        case albumDetail = "专辑详情"
        case artistDetail = "歌手详情"
        case songComments = "歌曲评论"
        case settings = "设置"

        /// 侧栏里出现的顶级栏目。详情页不出现在侧栏，只靠返回键退出。
        static var sidebarPages: [Page] {
            [.discover, .search, .topList, .radio, .personalFM,
             .myMusic, .liked, .local, .recent, .messages]
        }

        /// 需要压入导航栈的详情页
        var isDetail: Bool { Page.detailPages.contains(self) }

        private static let detailPages: Set<Page> = [
            .playlistDetail, .radioDetail, .albumDetail, .artistDetail, .songComments,
        ]

        var systemImage: String {
            switch self {
            case .discover: return "music.note.house"
            case .search: return "magnifyingglass"
            case .topList: return "list.number"
            case .radio: return "dot.radiowaves.left.and.right"
            case .personalFM: return "waveform.badge.magnifyingglass"
            case .myMusic: return "music.note.list"
            case .liked: return "heart"
            case .local: return "folder"
            case .recent: return "clock"
            case .messages: return "bell"
            case .profile: return "person.crop.circle"
            case .playlistDetail: return "music.note.list"
            case .radioDetail: return "dot.radiowaves.left.and.right"
            case .albumDetail: return "square.stack"
            case .artistDetail: return "person.wave.2"
            case .songComments: return "text.bubble"
            case .settings: return "gearshape"
            }
        }
    }
}
