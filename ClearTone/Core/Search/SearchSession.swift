import Foundation
import Combine

/// 搜索会话：把「输入框草稿」与「已提交的查询」彻底分开，并给所有在途请求做代次隔离。
///
/// 为什么从 `SearchView` 抽出来：这两个 bug 都只在异步边界上出现，
/// 留在视图的 `@State` 里没法写回归测试（本仓库第二轮复核就是这么漏掉的）。
///
/// 三条不变量：
/// 1. `draftQuery` 只是草稿。**只有 `submit()` 才会把草稿变成一次真正的查询**。
/// 2. 分页和失败重试只读 `activeQuery`/`activeType`
///    ——也就是产生当前结果集的那次提交，绝不读草稿。否则用户改了几个字没按回车，
///    下一个滚动就会拿新词去翻页并追加到旧结果后面。
/// 3. 每次提交/重置/离页都递增 `generation`，所有迟到回调一律丢弃：
///    清空搜索框后旧请求返回，不得把已经清掉的结果再填回来。
@MainActor
final class SearchSession: ObservableObject {
    /// 输入框当前内容（草稿）。仅 `submit()` 会读取它发起查询。
    @Published var draftQuery: String = ""
    /// 当前结果集；nil 表示「没有结果集」而不是「结果为空」
    @Published private(set) var result: SearchResult?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// 翻页在途。与 `isLoading` 分开：后者只覆盖**整页搜索**，
    /// 翻页期间它恒为 false，于是「加载更多」按钮在弱网下既不禁用也没有进度。
    @Published private(set) var isLoadingMore = false
    /// 翻页失败的独立错误。与 `errorMessage` 分开：翻页失败**不该**把已有结果清掉
    /// 换成错误页（那是整页搜索失败的语义），只在列表底部给一条可重试的提示。
    @Published private(set) var paginationError: String?

    /// 当前结果集对应的已提交参数（结果集的身份）
    private(set) var activeQuery: String?
    private(set) var activeType: SearchType?
    private(set) var currentPage = 1

    /// 结果该按哪种类型渲染：跟随**已提交的类型**，而不是 Picker 的当前值。
    /// 否则改一下类型选择就会把旧结果的列表形态换掉（对着歌单结果显示歌手行）。
    var displayType: SearchType { activeType ?? .song }
    /// 是否已有结果集（登录态变化时决定要不要重搜）
    var hasActiveQuery: Bool { activeQuery != nil }

    var keyword: String { draftQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasUnsubmittedDraft: Bool { !keyword.isEmpty && keyword != activeQuery }
    var lastSubmittedQuery: String? { activeQuery ?? interrupted?.query }
    private var interrupted: (query: String, type: SearchType)?
    private var generation = 0
    private var searchTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?

    private let provider: MusicProvider
    private let pageSize = 30

    init(provider: MusicProvider = NeteaseProvider.shared) {
        self.provider = provider
    }

    // MARK: - 查询

    // 键盘删除、系统搜索框清除和工具栏的 × 共享同一个重置入口。
    func editDraft(_ text: String) {
        guard text != draftQuery else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reset()
        } else {
            draftQuery = text
        }
    }

    /// 只重启用户已提交且离页时被取消的首页。普通草稿或已加载的分页不发请求。
    func resumeInterruptedSearch(type: SearchType) {
        guard let pending = interrupted else { return }
        guard pending.type == type else { interrupted = nil; return }
        guard pending.query == keyword else { return }
        start(query: pending.query, type: type)
    }

    /// 收起建议时复用已加载的结果。原请求若在离页时被取消，只重启那一次提交。
    func returnToLastSearch() {
        guard let query = lastSubmittedQuery else { return }
        draftQuery = query
        if let pending = interrupted { start(query: pending.query, type: pending.type) }
    }

    /// 提交当前草稿（回车 / 切换搜索类型）。空草稿不发起请求。
    func submit(type: SearchType) {
        let query = keyword
        guard !query.isEmpty else { return }
        start(query: query, type: type)
    }

    /// 失败重试：重跑产生这次失败的那次查询，而不是重跑当前草稿
    func retry(type: SearchType) {
        guard let query = activeQuery else {
            submit(type: type)
            return
        }
        start(query: query, type: activeType ?? type)
    }

    /// 登录态变化后重搜：草稿优先（输入框里写的就是它，界面与结果才对得上），
    /// 草稿已空则退回到已提交查询。
    func refreshDataContext(type: SearchType) {
        if keyword.isEmpty {
            guard let query = activeQuery else { return }
            start(query: query, type: activeType ?? type)
            return
        }
        submit(type: type)
    }

    private func start(query: String, type: SearchType) {
        interrupted = nil
        generation += 1
        let generation = self.generation
        searchTask?.cancel()
        searchTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        // 记录结果集身份：分页与重试之后只认这一份参数
        activeQuery = query
        activeType = type
        currentPage = 1
        isLoading = true
        errorMessage = nil
        isLoadingMore = false
        paginationError = nil

        searchTask = Task {
            do {
                let found = try await provider.search(query: query, type: type, page: 1, limit: pageSize)
                guard !Task.isCancelled, generation == self.generation else { return }
                var first = SearchResult()
                first.appendPage(found, type: type)
                self.result = first
                isLoading = false
            } catch {
                guard !Task.isCancelled, generation == self.generation else { return }
                errorMessage = error.ctUserMessage
                isLoading = false
                // 必须丢掉上一次查询的结果集。留着它有两个后果：
                // ① `displayType` 跟着**新**类型走，界面会用 B 的列表形态去渲染 A 的数据；
                // ② `activeQuery`/`activeType` 已经是 B，而 `result` 还是 A 且 `hasMore`
                //    可能为 true —— 此时 `loadMore()` 会把 **B 的第 2 页追加进 A 的列表**。
                // 失败态本来就由 `errorMessage` 三态互斥地盖住了结果区，清掉不损失任何信息。
                result = nil
            }
        }
    }

    /// 加载下一页并追加。
    ///
    /// 参数全部取自已提交的那次查询（`activeQuery`/`activeType`），
    /// 不看 `draftQuery`：用户改了输入框没按回车时，翻页仍必须是同一个查询的第 2 页。
    func loadMore() {
        guard let result, result.hasMore, !isLoading, !isLoadingMore, loadMoreTask == nil,
              let query = activeQuery, let type = activeType else { return }
        let generation = self.generation
        let page = currentPage + 1
        currentPage = page
        isLoadingMore = true
        paginationError = nil

        loadMoreTask = Task {
            // 只有「本次分页仍属于当前代次」时才清空句柄：reset/新搜索已经作废了它，
            // 无条件置 nil 会把后来那次 loadMore 的在途句柄一起清掉，
            // 于是下一次翻页会在上一次还没回来时再次发起，页码错乱。
            defer {
                if generation == self.generation {
                    loadMoreTask = nil
                    isLoadingMore = false
                }
            }
            do {
                let more = try await provider.search(query: query, type: type, page: page, limit: pageSize)
                // 期间发起了新搜索 / 清空了结果集：本次分页作废，旧结果不得混入
                guard !Task.isCancelled, generation == self.generation else { return }
                self.result?.appendPage(more, type: type)
            } catch {
                guard !Task.isCancelled, generation == self.generation else { return }
                currentPage = page - 1
                // 翻页失败原先**只回滚页码**，不设任何错误 —— 点「加载更多」像没反应，
                // 用户只能改词重搜才能恢复。给一条独立的分页错误 + 保留旧结果。
                paginationError = error.ctUserMessage
            }
        }
    }

    // MARK: - 重置

    /// 清空搜索（输入框叉号）：作废在途请求并重置结果、分页、加载与错误态
    func reset() {
        interrupted = nil
        generation += 1
        searchTask?.cancel()
        searchTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        activeQuery = nil
        activeType = nil
        result = nil
        currentPage = 1
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        paginationError = nil
        draftQuery = ""
    }

    /// 离开搜索页：作废在途请求，尽量保留已有结果（回到页面时不该重新加载一遍）。
    ///
    /// `isLoading` 必须复位 —— 任务已被取消，不会再有回调把它置回 false，
    /// 留着 true 会让回到页面时永远卡在转圈，且 `loadMore` 的 `!isLoading` 也会被卡死。
    func cancelInFlight() {
        // 页码必须先回滚。`loadMore()` 在**发起请求前**就同步把 `currentPage` 加了 1，
        // 而失败分支的 `guard !Task.isCancelled ... else { return }` 会让取消路径
        // 跳过 `currentPage = page - 1`。于是：滚到第 2 页 → 在途时切走侧栏
        // （`onDisappear` 调这里）→ 回来再滚 → 直接请求**第 3 页**，
        // 31–60 条永久缺失，界面上看不出任何异常。
        let hadInFlightPagination = loadMoreTask != nil
        // 整页搜索在途（`isLoading`）时，`activeQuery` 指向的是**还没有结果**的新查询，
        // 而 `result` 还是上一份结果集的。只保留 result 会留下「身份=新查询 / 数据=旧结果」
        // 的错配：回到页面时 onAppear 因为 `activeQuery` 已等于输入词而不再重搜，
        // 界面用新类型的形态渲染旧数据，`loadMore` 还会把新查询的第 2 页追加进旧列表。
        // 中断的请求单独记录，回页时只恢复已提交的查询。
        let hadInFlightSearch = isLoading
        generation += 1
        searchTask?.cancel()
        searchTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        if hadInFlightSearch {
            if let activeQuery, let activeType { interrupted = (activeQuery, activeType) }
            activeQuery = nil
            activeType = nil
            result = nil
            currentPage = 1
            errorMessage = nil
            paginationError = nil
        }
        if hadInFlightPagination { currentPage = max(1, currentPage - 1) }
        isLoading = false
        isLoadingMore = false
    }
}

extension SearchResult {
    // 搜索排名可能在翻页间变化。保留首次出现的位置，翻页仍按服务端页码推进。
    mutating func appendPage(_ page: SearchResult, type: SearchType) {
        let previousCount = loadedCount
        func appendUnique<Item: Identifiable>(_ incoming: [Item], to rows: inout [Item]) {
            var seen = Set(rows.map(\.id))
            rows.append(contentsOf: incoming.filter { seen.insert($0.id).inserted })
        }
        switch type {
        case .song: appendUnique(page.songs, to: &songs)
        case .artist: appendUnique(page.artists, to: &artists)
        case .album: appendUnique(page.albums, to: &albums)
        case .playlist: appendUnique(page.playlists, to: &playlists)
        }
        if page.totalCount > 0 { totalCount = page.totalCount }
        hasMore = page.hasMore && !page.isEmpty
        lastPageWasDuplicate = hasMore && loadedCount == previousCount
    }

    // 在去重前按返回页大小判断。明确的 hasMore 优先于估算。
    func canLoadNextPage(reported: Bool?, page: Int, limit: Int) -> Bool {
        guard !isEmpty, page > 0, limit > 0 else { return false }
        if let reported { return reported }
        if totalCount > 0 { return page <= (totalCount - 1) / limit }
        return loadedCount >= limit
    }

    var loadedCount: Int { songs.count + artists.count + albums.count + playlists.count }
}
