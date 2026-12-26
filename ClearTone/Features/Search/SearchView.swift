import SwiftUI
import UniformTypeIdentifiers

struct SearchView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var player: PlayerController
    @Environment(\.colorScheme) var colorScheme

    /// 搜索状态机（草稿/已提交分离 + 在途请求代次隔离），见 SearchSession
    @ObservedObject var session: SearchSession
    @Binding var searchType: SearchType
    @StateObject private var assist = SearchAssistStore()
    @State private var isShowingAssist = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            typePicker

            if isShowingAssist {
                SearchAssistPanel(
                    keyword: session.draftQuery,
                    canReturn: session.lastSubmittedQuery != nil,
                    onPick: { term in
                        session.draftQuery = term
                        submit()
                    },
                    onPickSuggestion: { suggestion in
                        dismissAssist()
                        open(suggestion)
                    },
                    onClose: closeAssist,
                    store: assist
                )
                .padding(.horizontal, CTSpacing.xl)
                .frame(maxHeight: .infinity, alignment: .top)
            } else if session.isLoading {
                ProgressView("正在搜索…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = session.errorMessage {
                ErrorView(message: error) {
                    session.retry(type: searchType)
                }
            } else if let result = session.result {
                if result.isEmpty {
                    EmptyStateView(
                        icon: "magnifyingglass",
                        title: "没有找到相关结果",
                        message: "试试更短的关键词，或切换搜索类型"
                    )
                } else {
                    SearchResultSummary(query: session.activeQuery ?? "", result: result)
                        .padding(.horizontal, CTSpacing.lg)
                        .padding(.bottom, CTSpacing.sm)
                    Divider()
                    SearchResultList(
                        result: result,
                        type: session.displayType,
                        isLoadingMore: session.isLoadingMore,
                        paginationError: session.paginationError,
                        onLoadMore: { session.loadMore() }
                    )
                }
            } else {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "搜索音乐",
                    message: "输入歌曲、歌手、专辑或歌单名称"
                )
            }
        }
        .background(CTColors.background(for: colorScheme))
        .onAppear {
            if let incoming = appState.pendingToolbarSearch {
                appState.pendingToolbarSearch = nil
                session.draftQuery = incoming
                if session.activeQuery != incoming || session.result == nil { submit() }
            } else {
                session.resumeInterruptedSearch(type: searchType)
                if session.hasUnsubmittedDraft || session.keyword.isEmpty { showAssist() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cleartoneFocusSearch)) { _ in
            isFieldFocused = true
            if !isShowingAssist { showAssist() }
        }
        .onDisappear {
            dismissAssist()
            session.cancelInFlight()
        }
        .onChange(of: appState.dataContextKey) { _, _ in
            // 登录态切换：重搜，避免展示上一个账号的结果
            session.refreshDataContext(type: searchType)
        }
    }

    // MARK: - 搜索栏（含热搜/历史/联想面板）

    private var searchBar: some View {
        HStack(spacing: CTSpacing.md) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索歌曲、歌手、专辑、歌单", text: Binding(
                    get: { session.draftQuery },
                    set: { text in
                        session.editDraft(text)
                        showAssist()
                    }
                ))
                .textFieldStyle(.plain)
                .focused($isFieldFocused)
                .onSubmit { submit() }
                .onChange(of: isFieldFocused) { _, focused in
                    if focused && !isShowingAssist { showAssist() }
                }
                .onKeyPress(.escape) {
                    guard isShowingAssist else { return .ignored }
                    closeAssist()
                    return .handled
                }
                if !session.draftQuery.isEmpty {
                    Button {
                        session.reset()
                        isFieldFocused = true
                        showAssist()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索内容")
                }
            }
            .padding(CTSpacing.md)
            .ctGlassSurface()

            Button("搜索", action: submit)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(session.keyword.isEmpty || (session.isLoading && !session.hasUnsubmittedDraft))
        }
        .padding(.horizontal, CTSpacing.xl)
        .padding(.vertical, CTSpacing.lg)
        .task { await assist.loadHotTerms() }
    }

    // MARK: - 类型选择

    private var typePicker: some View {
        Picker("类型", selection: $searchType) {
            ForEach(SearchType.allCases, id: \.self) { type in
                Text(type.rawValue).tag(type)
            }
        }
        .ctPageTabs()
        .onChange(of: searchType) { _, _ in
            if !session.keyword.isEmpty { submit() }
        }
    }

    private func showAssist() {
        isShowingAssist = true
        assist.querySuggestions(session.keyword)
    }

    private func dismissAssist() {
        isShowingAssist = false
        isFieldFocused = false
        assist.clearSuggestions()
    }

    private func closeAssist() {
        session.returnToLastSearch()
        dismissAssist()
    }

    private func submit() {
        guard !session.keyword.isEmpty else { return }
        dismissAssist()
        guard !session.isLoading || session.hasUnsubmittedDraft || searchType != session.activeType else { return }
        session.draftQuery = session.keyword
        assist.recordSearch(session.keyword)
        session.submit(type: searchType)
    }

    private func open(_ suggestion: SearchSuggestion) {
        switch suggestion.kind {
        case .song:
            // 单曲联想没有完整播放元数据，进入对应单曲搜索。
            session.draftQuery = suggestion.title
            if searchType == .song { submit() }
            else { searchType = .song }
        case .artist:
            appState.openArtist(suggestion.targetID)
        case .album:
            appState.openAlbum(suggestion.targetID)
        case .playlist:
            appState.openPlaylist(suggestion.targetID)
        }
    }
}

struct SearchResultList: View {
    let result: SearchResult
    let type: SearchType
    let isLoadingMore: Bool
    let paginationError: String?
    let onLoadMore: () -> Void
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                switch type {
                case .song:
                    ForEach(result.songs) { song in
                        SongRowView(song: song, onPlay: {
                            player.play(songs: result.songs, startAt: result.songs.firstIndex(of: song) ?? 0)
                        })
                        .onAppear { triggerLoadMoreIfNeeded(song.id) }
                    }
                case .artist:
                    // 歌手/专辑/歌单此前只渲染裸 Text，点不进去也看不出封面。
                    // 三者现在都是可点的卡片，并各自触发分页。
                    grid {
                        ForEach(result.artists) { artist in
                            ArtistCardView(artist: artist) {
                                appState.openArtist(artist.id)
                            }
                            .onAppear { triggerLoadMoreIfNeeded(artist.id) }
                        }
                    }
                case .album:
                    grid {
                        ForEach(result.albums) { album in
                            AlbumCardView(album: album) {
                                appState.openAlbum(album.id)
                            }
                            .onAppear { triggerLoadMoreIfNeeded(album.id) }
                        }
                    }
                case .playlist:
                    ForEach(result.playlists) { playlist in
                        PlaylistRowView(playlist: playlist) {
                            appState.openPlaylist(playlist.id)
                        }
                        .onAppear { triggerLoadMoreIfNeeded(playlist.id) }
                    }
                }

                if isLoadingMore {
                    ProgressView("正在加载更多…").padding(CTSpacing.md)
                } else if let paginationError {
                    HStack {
                        Text(paginationError).foregroundStyle(.secondary)
                        Button("重试加载更多", action: onLoadMore)
                    }.padding(CTSpacing.md)
                } else if result.hasMore {
                    VStack(spacing: CTSpacing.sm) {
                        if result.lastPageWasDuplicate {
                            Text("这一页没有新的结果").foregroundStyle(.secondary)
                        }
                        Button(result.lastPageWasDuplicate ? "查看下一页" : "加载更多", action: onLoadMore)
                    }.padding(CTSpacing.md)
                }
            }
            .padding(.bottom, CTSpacing.xl)
        }
    }

    /// 三种非单曲类型共用同一套网格布局。
    ///
    /// 不能写成 `grid(of:content:)` 泛型形式：`@ViewBuilder` 产生的闭包是
    /// non-escaping，而 ForEach 需要 escaping 闭包，Swift 会直接拒绝编译。
    @ViewBuilder
    private func grid(@ViewBuilder content: () -> some View) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 130), spacing: CTSpacing.lg)],
            spacing: CTSpacing.lg
        ) {
            content()
                .padding(.horizontal, CTSpacing.lg)
                .padding(.top, CTSpacing.md)
        }
    }

    /// 滚到最后一项就加载下一页 —— 此前只有单曲分支接了 onLoadMore，
    /// 于是歌手/专辑/歌单永远停在第一页 30 条。
    private func triggerLoadMoreIfNeeded(_ id: String) {
        guard result.hasMore, !result.lastPageWasDuplicate, paginationError == nil, !isLoadingMore else { return }
        switch type {
        case .song: if id == result.songs.last?.id { onLoadMore() }
        case .artist: if id == result.artists.last?.id { onLoadMore() }
        case .album: if id == result.albums.last?.id { onLoadMore() }
        case .playlist: if id == result.playlists.last?.id { onLoadMore() }
        }
    }
}

struct SongRowView: View {
    let song: Song
    let onPlay: () -> Void
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme
    @State private var isHovering = false
    @State private var showAddToPlaylist = false

    private var isLiked: Bool { appState.isLiked(song.id) }

    var body: some View {
        HStack(spacing: CTSpacing.md) {
            // 封面
            CoverImage(url: song.coverURL, size: 40) {
                RoundedRectangle(cornerRadius: CTRadius.small)
                    .fill(CTColors.overlay(for: colorScheme))
                    .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
            }
            .frame(width: 40, height: 40)
            .cornerRadius(CTRadius.small)

            // 信息
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(CTTypography.bodyMedium)
                    .foregroundStyle(
                        song.isPlayable ? CTColors.textPrimary(for: colorScheme) : CTColors.textSecondary(for: colorScheme)
                    )
                    .lineLimit(1)

                HStack(spacing: CTSpacing.xs) {
                    if !song.isPlayable, let reason = song.unavailableReason {
                        Text(reason)
                            .font(CTTypography.caption)
                            .foregroundStyle(CTColors.accent(for: colorScheme))
                    }
                    ArtistNameLinks(artists: song.artists)
                }
            }

            Spacer()

            // 收藏
            if song.source == .netease {
                Button(action: { Task { await appState.toggleLike(song) } }) {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.body)
                        .foregroundStyle(isLiked ? CTColors.accent(for: colorScheme) : CTColors.textSecondary(for: colorScheme))
                }
                .buttonStyle(.plain)
                // 冷却中也要禁用：否则用户看到「心形弹回去了」就再点一次，
                // 而每一次重试都会把网易云的限流窗口延长（见 AppState 的护栏注释）
                .disabled(!appState.canPerformWrite || appState.isLikeWriteCoolingDown)
                .opacity(appState.isLoggedIn ? (appState.isLikeWriteCoolingDown ? 0.4 : 1) : 0.4)
                .help(heartHelpText)
                .accessibilityLabel(isLiked ? "取消喜欢" : "喜欢")
            }

            // 时长
            Text(formatDuration(song.duration))
                .font(CTTypography.caption)
                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                .monospacedDigit()

            // 播放按钮
            if song.isPlayable {
                Button(action: onPlay) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(CTColors.accent(for: colorScheme))
                }
                .buttonStyle(.plain)
                .opacity(isHovering ? 1 : 0.65)
                .accessibilityLabel("播放：\(song.title)")
            }
        }
        .padding(.horizontal, CTSpacing.lg)
        .padding(.vertical, CTSpacing.sm)
        .background(player.currentSong?.id == song.id ? CTColors.accentSubtle(for: colorScheme) : (isHovering ? CTColors.overlay(for: colorScheme) : Color.clear))
        .clipShape(RoundedRectangle(cornerRadius: CTRadius.medium))
        .onHover { isHovering = $0 }
        // 双击整行播放。放在行上而不是 List 上，这样每个列表各自决定
        // 「这一行的播放」是什么语义（队列替换 vs 追加）。
        // contentShape 确保空白区域也能接收点击，否则只有文字/图片命中。
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard song.isPlayable else { return }
            onPlay()
        }
        .contextMenu { songContextMenu }
        // 拖到队列面板上入队。载荷类型的编解码只在 `SongTransfer` 一处定义
        // （Playback/SongTransfer.swift），不会因为两个地方各写一份而对不上。
        .draggable(SongTransfer(song: song))
        .sheet(isPresented: $showAddToPlaylist) {
            AddToPlaylistSheet(songs: [song])
                .environmentObject(appState)
                .environmentObject(player)
        }
    }

    @ViewBuilder
    private var songContextMenu: some View {
        Button("立即播放") { onPlay() }.disabled(!song.isPlayable)
        Button("下一首播放") { player.insertNext(song) }
        Button("加入队列") { player.appendToQueue(song) }

        if song.source == .netease {
            Divider()
            Button(isLiked ? "取消喜欢" : "喜欢") {
                Task { await appState.toggleLike(song) }
            }
            .disabled(!appState.canPerformWrite)

            Button("添加到歌单…") { showAddToPlaylist = true }
                .disabled(!appState.canPerformWrite)

            Button("查看评论") { appState.openComments(for: song) }
        }
    }

    private var heartHelpText: String {
        guard appState.isLoggedIn else { return "登录后可添加到喜欢的音乐" }
        if appState.isLikeWriteCoolingDown {
            // 必须写清「这是限流、别再点」——否则用户只会以为 App 卡住，
            // 然后继续点，把限流窗口越拖越长
            return "操作太频繁，请 \(appState.likeCooldownRemaining) 秒后再试"
        }
        return isLiked ? "取消喜欢" : "喜欢"
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

struct PlaylistRowView: View {
    let playlist: Playlist
    var isSubscribed: Bool? = nil
    var onTap: (() -> Void)? = nil
    @Environment(\.colorScheme) var colorScheme
    @State private var isHovering = false

    var body: some View {
        Button { onTap?() } label: {
        HStack(spacing: CTSpacing.md) {
            CoverImage(url: playlist.coverURL, size: 48) {
                RoundedRectangle(cornerRadius: CTRadius.small)
                    .fill(CTColors.overlay(for: colorScheme))
                    .overlay(Image(systemName: "music.note.list").foregroundStyle(.secondary))
            }
            .frame(width: 48, height: 48)
            .cornerRadius(CTRadius.small)

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(CTTypography.bodyMedium)
                    .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                    .lineLimit(1)
                HStack(spacing: CTSpacing.xs) {
                    Text("\(playlist.trackCount) 首")
                        .font(CTTypography.caption)
                        .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                    if let creator = playlist.creatorName, !creator.isEmpty {
                        Text("· \(creator)")
                            .font(CTTypography.caption)
                            .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                            .lineLimit(1)
                    }
                    if isSubscribed == true {
                        Image(systemName: "heart.fill")
                            .font(.caption2)
                            .foregroundStyle(CTColors.accent(for: colorScheme))
                            .help("已收藏")
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, CTSpacing.lg)
        .padding(.vertical, CTSpacing.sm)
        .contentShape(Rectangle())
        .background(isHovering ? CTColors.overlay(for: colorScheme) : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("打开歌单：\(playlist.name)")
    }
}

struct ErrorView: View {
    let message: String
    let retryAction: () -> Void
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack(spacing: CTSpacing.lg) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundStyle(CTColors.textSecondary(for: colorScheme).opacity(0.5))
            Text("加载失败")
                .font(CTTypography.sectionTitle)
                .foregroundStyle(CTColors.textPrimary(for: colorScheme))
            Text(message)
                .font(CTTypography.body)
                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                .multilineTextAlignment(.center)
            Button(L10n.Common.retry, action: retryAction)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack(spacing: CTSpacing.md) {
            Image(systemName: icon)
                .font(.system(size: 44))
                .foregroundStyle(CTColors.textSecondary(for: colorScheme).opacity(0.5))
            Text(title)
                .font(CTTypography.sectionTitle)
                .foregroundStyle(CTColors.textPrimary(for: colorScheme))
            Text(message)
                .font(CTTypography.body)
                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
