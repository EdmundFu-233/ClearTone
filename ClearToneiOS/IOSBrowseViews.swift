import SwiftUI

struct IOSDiscoverView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var topLists = TopListSession()
    @StateObject private var playlists = RecommendationSection<Playlist>()
    @StateObject private var daily = RecommendationSection<Song>()
    @State private var playlistRetry = UUID()
    @State private var dailyRetry = UUID()
    @State private var topListRetry = UUID()

    private let provider = NeteaseProvider.shared
    private var context: String { appState.isLoggedIn ? appState.dataContextKey : "guest" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if appState.isLoggedIn { dailySection } else { loginCard }
                playlistSection
                topListSection
            }
            .padding(16).frame(maxWidth: 900).frame(maxWidth: .infinity)
        }
        .background(IOSTheme.background)
        .navigationTitle("发现")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            async let recommendations: Void = loadPlaylists(refresh: true)
            async let daily: Void = loadDaily(refresh: true)
            async let topLists: Void = loadTopLists(refresh: true)
            _ = await (recommendations, daily, topLists)
        }
        .task(id: "\(context):\(playlistRetry)") { await loadPlaylists(refresh: false) }
        .task(id: "\(context):\(dailyRetry)") { await loadDaily(refresh: false) }
        .task(id: topListRetry) { await loadTopLists(refresh: false) }
    }

    private var loginCard: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                Text("登录后查看每日推荐").font(.headline)
                Text("每天 30 首根据你的口味挑选的歌曲").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("登录") { appState.isLoginPresented = true }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
        .iosCard()
    }

    /// 分区标题，右侧跟「查看全部」。
    private func sectionHeader<Destination: View>(
        _ title: String, showsAll: Bool, @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        HStack {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if showsAll {
                NavigationLink(destination: destination) {
                    Text("查看全部").font(.subheadline).frame(minHeight: 44)
                }
                .accessibilityLabel("查看全部\(title)")
            }
        }
        .frame(minHeight: 44)
    }

    private var dailySection: some View {
        let section = daily.snapshot(for: context)
        return VStack(alignment: .leading, spacing: 8) {
            if let song = section.items.first {
                NavigationLink {
                    IOSSongListView(title: "每日推荐", songs: section.items)
                } label: {
                    HStack(spacing: 12) {
                        IOSCover(url: song.coverURL, size: 56)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("每日推荐").font(.headline)
                            Text("\(section.items.count) 首 · \(song.title)")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .iosCard()
                }.buttonStyle(.plain)
            }
            if section.isLoading, section.items.isEmpty { ProgressView("正在加载每日推荐…") }
            if let error = section.error {
                if error == .notLoggedIn || error == .sessionExpired {
                    Button("重新登录，查看每日推荐") { appState.isLoginPresented = true }
                } else {
                    IOSFailure(message: error.userFacingMessage) { dailyRetry = UUID() }
                }
            } else if section.items.isEmpty, !section.isLoading {
                Text("暂无每日推荐").foregroundStyle(.secondary)
            }
        }
    }

    private var playlistSection: some View {
        let section = playlists.snapshot(for: context)
        let previewCount = typeSize.isAccessibilitySize ? 2 : 4
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("推荐歌单", showsAll: section.items.count > previewCount) {
                ScrollView {
                    playlistGrid(section.items)
                        .padding(16).frame(maxWidth: 900).frame(maxWidth: .infinity)
                }
                .background(IOSTheme.background)
                .navigationTitle("推荐歌单")
            }
            if section.isLoading, section.items.isEmpty { ProgressView("正在加载推荐歌单…") }
            if !section.items.isEmpty {
                playlistGrid(Array(section.items.prefix(previewCount)))
            }
            if let error = section.error {
                IOSFailure(message: error.userFacingMessage) { playlistRetry = UUID() }
            } else if section.items.isEmpty, !section.isLoading {
                Text("暂无推荐歌单").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func playlistGrid(_ playlists: [Playlist]) -> some View {
        if typeSize.isAccessibilitySize {
            LazyVStack(spacing: 12) {
                ForEach(playlists) { IOSPlaylistRow(playlist: $0) }
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 220), spacing: 12)], spacing: 16) {
                ForEach(playlists) { IOSPlaylistCard(playlist: $0) }
            }
        }
    }

    private var topListSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("排行榜", showsAll: !topLists.lists.isEmpty) {
                List(topLists.lists) { list in IOSTopListRow(list: list) }
                    .navigationTitle("排行榜")
            }
            if topLists.isLoading { ProgressView("正在加载榜单…") }
            if let error = topLists.errorMessage {
                IOSFailure(message: error) { topListRetry = UUID() }
            }
            if !topLists.lists.isEmpty {
                let preview = Array(topLists.lists.prefix(3))
                VStack(spacing: 0) {
                    ForEach(preview) { list in
                        IOSTopListRow(list: list, showsChevron: true).padding(.vertical, 6)
                        if list.id != preview.last?.id { Divider().padding(.leading, 68) }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(IOSTheme.surface, in: RoundedRectangle(cornerRadius: IOSTheme.radius))
            } else if !topLists.isLoading, topLists.errorMessage == nil {
                Text("暂无榜单").foregroundStyle(.secondary)
            }
        }
    }

    private func loadPlaylists(refresh: Bool) async {
        await playlists.load(for: context) {
            if refresh { await provider.invalidateCache(pathPrefix: "/personalized") }
            return try await provider.fetchRecommendPlaylists()
        }
    }

    private func loadDaily(refresh: Bool) async {
        let context = context
        guard appState.isLoggedIn else {
            daily.reset(for: context)
            return
        }
        await daily.load(for: context) {
            if refresh { await provider.invalidateCache(pathPrefix: "/recommend/songs") }
            return try await provider.fetchDailyRecommendSongs()
        }
    }

    private func loadTopLists(refresh: Bool) async {
        if refresh { await provider.invalidateCache(pathPrefix: "/toplist") }
        await topLists.load()
    }
}

private struct IOSTopListRow: View {
    let list: TopList
    /// 列表自带箭头；放进卡片里时要自己画。
    var showsChevron = false
    var body: some View {
        NavigationLink { IOSCollectionView(kind: .playlist(list.id)) } label: {
            HStack(spacing: 12) {
                IOSCover(url: list.coverURL, size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(list.name).foregroundStyle(.primary)
                    if let frequency = list.updateFrequency {
                        Text(frequency).font(.caption).foregroundStyle(.secondary)
                    } else if list.trackCount > 0 {
                        Text("\(list.trackCount) 首").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if showsChevron {
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }.padding(.vertical, 4).contentShape(Rectangle())
        }
    }
}

struct IOSSearchView: View {
    @ObservedObject var session: SearchSession
    @ObservedObject var assist: SearchAssistStore
    @Binding var type: SearchType
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var clearingHistory = false
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var player: PlayerController
    var body: some View {
        List {
            if typeSize.isAccessibilitySize || (widthClass == .compact && typeSize >= .xxLarge) {
                typePicker.pickerStyle(.menu)
            } else {
                typePicker.pickerStyle(.segmented)
            }
            if session.hasUnsubmittedDraft {
                draftSection
            } else if session.isLoading {
                ProgressView("正在搜索…").frame(maxWidth: .infinity)
            } else if let error = session.errorMessage {
                IOSFailure(message: error) { session.retry(type: type) }
            } else if let result = session.result {
                if result.isEmpty {
                    ContentUnavailableView.search(text: session.activeQuery ?? "")
                } else {
                    SearchResultSummary(query: session.activeQuery ?? "", result: result)
                        .listRowBackground(Color.clear)
                }
                switch session.displayType {
                case .song:
                    ForEach(result.songs) { song in
                        IOSSongRow(song: song) {
                            guard let index = result.songs.firstIndex(where: { $0.id == song.id }) else { return }
                            player.play(songs: result.songs, startAt: index)
                        }
                    }
                case .playlist: ForEach(result.playlists) { IOSPlaylistRow(playlist: $0) }
                case .album:
                    ForEach(result.albums) { album in
                        NavigationLink { IOSCollectionView(kind: .album(album.id)) } label: {
                            HStack { IOSCover(url: album.coverURL); Text(album.name) }
                        }
                    }
                case .artist:
                    ForEach(result.artists) { artist in
                        NavigationLink { IOSCollectionView(kind: .artist(artist.id)) } label: {
                            HStack { IOSCover(url: artist.avatarURL); Text(artist.displayNameWithAlias) }
                        }
                    }
                }
                if session.isLoadingMore {
                    ProgressView("正在加载更多…").frame(maxWidth: .infinity)
                } else if let error = session.paginationError {
                    IOSFailure(message: error) { session.loadMore() }
                } else if result.hasMore {
                    Button { session.loadMore() } label: {
                        VStack(spacing: 4) {
                            if result.lastPageWasDuplicate {
                                Text("这一页没有新的结果").font(.caption).foregroundStyle(.secondary)
                            }
                            Label(result.lastPageWasDuplicate ? "查看下一页" : "加载更多", systemImage: "chevron.down")
                        }.frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            } else {
                if !assist.history.isEmpty {
                    Section {
                        ForEach(assist.history, id: \.self) { query in
                            Button { search(query) } label: { Label(query, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary) }
                                .swipeActions { Button("删除", role: .destructive) { assist.removeHistory(query) } }
                        }
                    } header: {
                        HStack { Text("最近搜索"); Spacer(); Button("清空") { clearingHistory = true } }
                    }
                }
                hotSearchSection
                if assist.history.isEmpty, assist.hotTerms.isEmpty,
                   !assist.isLoadingHot, assist.hotError == nil {
                    ContentUnavailableView("搜索音乐", systemImage: "magnifyingglass", description: Text("输入歌曲、歌手、专辑或歌单名称"))
                }
            }
        }
        .navigationTitle("搜索")
        .searchable(text: Binding(
            get: { session.draftQuery },
            set: { value in
                session.editDraft(value)
                updateSuggestions()
            }
        ), placement: .navigationBarDrawer(displayMode: .always), prompt: "歌曲、歌手、专辑、歌单")
        .onSubmit(of: .search) { search(session.keyword) }
        .onChange(of: appState.dataContextKey) { _, _ in
            assist.clearSuggestions()
            session.refreshDataContext(type: type)
        }
        .onDisappear { session.cancelInFlight(); assist.clearSuggestions() }
        .onAppear {
            session.resumeInterruptedSearch(type: type)
            updateSuggestions()
        }
        .task { await assist.loadHotTerms() }
        .confirmationDialog("清空最近搜索？", isPresented: $clearingHistory, titleVisibility: .visible) {
            Button("清空", role: .destructive) { assist.clearHistory() }
        }
    }

    private var typePicker: some View {
        Picker("搜索类型", selection: Binding(
            get: { type },
            set: { selected in
                guard selected != type else { return }
                type = selected
                if !session.keyword.isEmpty { search(session.keyword) }
            }
        )) {
            ForEach(SearchType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.accessibilityValue(type.rawValue)
    }

    private var draftSection: some View {
        Group {
            Button { search(session.keyword) } label: {
                Label("搜索「\(session.keyword)」", systemImage: "magnifyingglass")
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let committed = session.lastSubmittedQuery {
                Button {
                    session.returnToLastSearch()
                    assist.clearSuggestions()
                } label: {
                    Label("返回「\(committed)」", systemImage: "arrow.uturn.backward")
                        .lineLimit(1).foregroundStyle(.secondary)
                }
            }
            if assist.isLoadingSuggestions {
                ProgressView("正在加载建议…").frame(maxWidth: .infinity)
            } else if !assist.suggestions.isEmpty {
                Section("搜索建议") {
                    ForEach(assist.suggestions) { suggestion in
                        suggestionRow(suggestion)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func suggestionRow(_ suggestion: SearchSuggestion) -> some View {
        switch suggestion.kind {
        case .song:
            Button {
                type = .song
                search(suggestion.title)
            } label: { suggestionLabel(suggestion, icon: "music.note", kind: "单曲") }
        case .artist:
            NavigationLink { IOSCollectionView(kind: .artist(suggestion.targetID)) } label: {
                suggestionLabel(suggestion, icon: "person", kind: "歌手")
            }
        case .album:
            NavigationLink { IOSCollectionView(kind: .album(suggestion.targetID)) } label: {
                suggestionLabel(suggestion, icon: "opticaldisc", kind: "专辑")
            }
        case .playlist:
            NavigationLink { IOSCollectionView(kind: .playlist(suggestion.targetID)) } label: {
                suggestionLabel(suggestion, icon: "music.note.list", kind: "歌单")
            }
        }
    }

    private func suggestionLabel(_ suggestion: SearchSuggestion, icon: String, kind: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(suggestion.title).foregroundStyle(.primary).lineLimit(2)
                if let subtitle = suggestion.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Text(kind).font(.caption).foregroundStyle(.secondary).fixedSize()
        }.frame(minHeight: 44).contentShape(Rectangle())
    }

    private func updateSuggestions() {
        if session.hasUnsubmittedDraft { assist.querySuggestions(session.keyword) }
        else { assist.clearSuggestions() }
    }

    /// 热门搜索。`loadHotTerms()` 的三个状态都要渲染 ——
    /// 只看 `hotTerms` 的话，加载中与失败都是「一片空白」，用户看不出区别，
    /// 失败后也没有重试入口。没有内容时整块不显示，由下面的空态兜住。
    @ViewBuilder
    private var hotSearchSection: some View {
        if assist.isLoadingHot || assist.hotError != nil || !assist.hotTerms.isEmpty {
            Section {
                if assist.isLoadingHot {
                    ProgressView("正在加载热门搜索…")
                } else if let error = assist.hotError {
                    IOSFailure(message: error) { Task { await assist.loadHotTerms() } }
                } else {
                    ForEach(Array(assist.hotTerms.enumerated()), id: \.element.id) { index, term in
                        Button { search(term.keyword) } label: {
                            HStack(spacing: 12) {
                                Text("\(index + 1)").font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(index < 3 ? IOSTheme.accent : Color.secondary)
                                    .frame(minWidth: 22, alignment: .leading)
                                Text(term.keyword).foregroundStyle(Color.primary)
                                Spacer(minLength: 0)
                                if let icon = term.icon, !icon.isEmpty {
                                    Text(icon).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("第 \(index + 1) 位，\(term.keyword)")
                    }
                }
            } header: { Text("热门搜索") }
        }
    }
    private func search(_ query: String) {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        guard !session.isLoading || session.activeQuery != keyword || type != session.activeType else { return }
        session.draftQuery = keyword
        assist.recordSearch(keyword)
        assist.clearSuggestions()
        session.submit(type: type)
    }
}

struct IOSCollectionView: View {
    let kind: MobileCollectionSession.Kind
    @StateObject private var session = MobileCollectionSession()
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var player: PlayerController
    @State private var expandedDescription = false
    var body: some View {
        List {
            Section {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                layout {
                    IOSCover(url: session.coverURL, size: 104)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(session.title).font(.title3.bold())
                        trackCount
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Button(action: playAll) {
                            if session.isPreparingPlayAll {
                                ProgressView().controlSize(.small)
                                Text("正在加载…")
                            } else if session.playAllError != nil {
                                Label("重试", systemImage: "arrow.clockwise")
                            } else {
                                Label("播放全部", systemImage: "play.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(session.isLoading || session.isPreparingPlayAll || (session.songs.isEmpty && !session.hasMore))
                        if let error = session.playAllError {
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }.padding(.vertical, 8)
                if let text = session.descriptionText, !text.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(expandedDescription ? nil : 3)
                        Button(expandedDescription ? "收起简介" : "展开简介") { expandedDescription.toggle() }.font(.caption.weight(.semibold))
                    }
                }
            }
            if session.isLoading, session.songs.isEmpty { ProgressView("正在加载歌曲…") }
            if let error = session.errorMessage, !session.isPageFailure {
                IOSFailure(message: error) { Task { await session.retry() } }
            }
            Section("歌曲") {
                // 取快照：翻页会让 `session.songs` 整体变长，而闭包是**点击时**才执行 ——
                // 直接读实时数组的话，`index` 可能已经指向另一首歌（越界由 PlayQueue
                // 兜住不会崩，但会从错误的位置开始播）。快照与当前渲染的行严格对应。
                let songs = session.songs
                ForEach(songs.indices, id: \.self) { index in
                    IOSSongRow(song: songs[index]) { player.play(songs: songs, startAt: index) }
                }
                if session.isLoadingMore {
                    ProgressView("正在加载更多…").frame(maxWidth: .infinity)
                } else if let error = session.errorMessage, session.isPageFailure {
                    IOSFailure(message: error) { Task { await session.retry() } }
                } else if session.hasMore {
                    Button { Task { await session.loadMore() } } label: {
                        Label("加载更多", systemImage: "chevron.down").frame(maxWidth: .infinity, minHeight: 44)
                    }.disabled(session.isLoading || session.isPreparingPlayAll)
                } else if session.songs.isEmpty, !session.isLoading, session.errorMessage == nil {
                    Text("暂无歌曲").foregroundStyle(.secondary)
                }
            }
            if !session.albums.isEmpty {
                Section("专辑") {
                    ForEach(session.albums) { album in
                        NavigationLink { IOSCollectionView(kind: .album(album.id)) } label: { HStack { IOSCover(url: album.coverURL); Text(album.name) } }
                    }
                }
            }
        }
        .navigationTitle(session.title).navigationBarTitleDisplayMode(.inline)
        .task(id: "\(kind)-\(appState.dataContextKey)") {
            await session.load(kind, contextKey: appState.dataContextKey)
        }
        // 下拉刷新必须绕过响应缓存：否则 300 秒内再拉会由缓存直接作答，
        // 手势看起来毫无反应（改歌单在别处被增删的典型场景）。
        .refreshable {
            await session.load(
                kind, forceRefresh: true, contextKey: appState.dataContextKey
            )
        }
        .onDisappear { session.cancel() }
    }

    @ViewBuilder
    private var trackCount: some View {
        if session.hasMore, session.total > 0 {
            Text("已加载 \(session.songs.count) / \(session.total) 首")
        } else if session.hasMore {
            Text("已加载 \(session.songs.count) 首")
        } else if !session.songs.isEmpty {
            Text("\(session.songs.count) 首歌曲")
        }
    }

    private func playAll() {
        let queue = player.queue
        let current = player.currentSong?.id
        let wasPlaying = player.playbackState.isPlayIntentActive
        Task {
            guard let complete = await session.preparePlayAll() else { return }
            // 补页期间的切歌、暂停或队列编辑优先于之前点下的「播放全部」。
            guard player.queue.items == queue.items, player.queue.currentIndex == queue.currentIndex,
                  player.currentSong?.id == current, player.playbackState.isPlayIntentActive == wasPlaying else { return }
            player.play(songs: complete)
        }
    }
}

struct IOSSongListView: View {
    let title: String
    let songs: [Song]
    @EnvironmentObject private var player: PlayerController
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            if songs.isEmpty { ContentUnavailableView("暂无歌曲", systemImage: "music.note") }
            else {
                Section {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("\(songs.count) 首歌曲").font(.subheadline).foregroundStyle(.secondary)
                        Button("播放全部", systemImage: "play.fill") { player.play(songs: songs) }.buttonStyle(IOSPrimaryButtonStyle())
                    }.padding(.vertical, 8)
                }
                ForEach(songs.indices, id: \.self) { index in
                    IOSSongRow(song: songs[index]) { player.play(songs: songs, startAt: index) }
                }
            }
        }.navigationTitle(title)
        // 本页持有的是**推入那一刻**的歌曲快照（如「喜欢的音乐」的 `likedSongs`）。
        // 账号切换（登录 / 退出 / 换号 / 会话失效）后不能再挂着上一个账号的数据，
        // 上下文一变就退出。这条原先由每个 tab 的 NavigationStack `.id(dataContextKey)`
        // 承担，但那个 `.id` 会让 TabView 在 iOS 26/27 上选中态与内容错位 ——
        // 「资料库」点不开正是它造成的，所以改成由快照页自己退出。
        .onChange(of: appState.dataContextKey) { _, _ in dismiss() }
    }
}
