import SwiftUI

/// 歌单详情页
/// （原在 `App/MainWindow.swift`，按 P2-11 拆出）

struct PlaylistDetailView: View {
    let playlistID: String
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var player: PlayerController
    @Environment(\.colorScheme) var colorScheme

    @State private var detail: PlaylistDetail?
    @State private var isLoading = false
    @State private var errorMessage: String?
    /// 加载代次：切换歌单时 .task(id:) 只保证取消旧 Task，但旧 load() 可能已跨过 await 恢复，
    /// 继续写共享的 detail，会把上一个歌单的条目覆盖到当前歌单上。用代次令牌做提交前校验。
    @State private var loadToken = UUID()
    @State private var isSubscribed: Bool?
    @State private var renameTarget: Playlist?
    @State private var deleteTarget: Playlist?
    @State private var pendingRemoval: [String] = []
    @State private var showRemoveConfirm = false
    @State private var playAllPending = false
    @State private var playAllError: String?
    @State private var isStreamingTracks = false
    /// 清单是否已经拉完整。不能靠「已加载数 < 总数」判断：服务端会略去
    /// 下架歌曲，实际曲目可能永远少于标称数量。
    @State private var tracksComplete = false
    @State private var playAllQueueSnapshot: [UUID] = []
    @State private var loadingPlaylistID = ""

    private let provider = NeteaseProvider.shared

    /// 管理权只由 creator.userId 推导；同为“我的歌单列表成员”不等于自建。
    private var isOwned: Bool {
        guard let playlist = detail?.playlist else { return false }
        return appState.canManagePlaylist(playlist)
    }

    private var tracks: [Song] { detail?.tracks ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            if isLoading {
                ProgressView("加载中...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage {
                ErrorView(message: error, retryAction: { Task { await load() } })
            } else if let detail {
                // 歌单头部
                HStack(alignment: .top, spacing: CTSpacing.lg) {
                    CoverImage(url: detail.playlist.coverURL, size: 160) {
                        RoundedRectangle(cornerRadius: CTRadius.medium)
                            .fill(CTColors.overlay(for: colorScheme))
                            .overlay(Image(systemName: "music.note.list").foregroundStyle(.secondary))
                    }
                    .frame(width: 160, height: 160)
                    .clipped()
                    .cornerRadius(CTRadius.medium)

                    VStack(alignment: .leading, spacing: CTSpacing.sm) {
                        Text(detail.playlist.name)
                            .font(CTTypography.pageTitle)
                            .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                        if let creator = detail.playlist.creatorName {
                            Text("创建者：\(creator)")
                                .font(CTTypography.caption)
                                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                        }
                        HStack(spacing: CTSpacing.sm) {
                            Text("\(detail.totalTrackCount) 首歌曲")
                                .font(CTTypography.caption)
                                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                            if !tracksComplete, tracks.count < detail.totalTrackCount {
                                // 分页仍在并发补齐，先给出进度避免用户以为加载卡死
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.6)
                                    .frame(width: 12, height: 12)
                                Text("已加载 \(tracks.count) 首")
                                    .font(CTTypography.caption)
                                    .foregroundStyle(CTColors.textSecondary(for: colorScheme).opacity(0.7))
                            }
                        }

                        HStack(spacing: CTSpacing.md) {
                            Button {
                                if !tracksComplete || isStreamingTracks {
                                    guard !playAllPending else { return }
                                    playAllPending = true
                                    playAllError = nil
                                    playAllQueueSnapshot = player.queue.items.map(\.id)
                                    // 分页已经失败/未在补：重新加载，成功后按完整清单播放。
                                    if !isStreamingTracks {
                                        Task { await load() }
                                    }
                                } else {
                                    player.play(songs: tracks, startAt: 0)
                                }
                            } label: {
                                if playAllPending {
                                    ProgressView().controlSize(.small)
                                    Text("正在准备全部曲目…")
                                } else {
                                    Label("播放全部", systemImage: "play.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(tracks.isEmpty || playAllPending)

                            PlaylistActionsMenu(
                                playlist: detail.playlist,
                                isOwned: isOwned,
                                isSubscribed: isSubscribed ?? detail.playlist.isSubscribed,
                                onSubscribe: { newValue in
                                    await subscribePlaylist(newValue)
                                },
                                onRename: isOwned ? { renameTarget = detail.playlist } : nil,
                                onDelete: isOwned ? { deleteTarget = detail.playlist } : nil
                            )
                        }
                        if let playAllError {
                            Text(playAllError)
                                .font(CTTypography.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                }
                .padding(CTSpacing.xl)

                List(tracks) { song in
                    SongRowView(song: song, onPlay: {
                        player.play(songs: tracks, startAt: tracks.firstIndex(of: song) ?? 0)
                    })
                    .contextMenu {
                        if isOwned && song.source == .netease {
                            Button("从这个歌单移除", role: .destructive) {
                                pendingRemoval = [song.id]
                                showRemoveConfirm = true
                            }
                        }
                    }
                }
            } else {
                EmptyStateView(icon: "music.note.list", title: "歌单", message: "歌单不存在")
            }
        }
        .background(CTColors.background(for: colorScheme))
        .sheet(item: $renameTarget) { playlist in
            PlaylistNameSheet(mode: .rename(playlist)) { name in
                let renamed = await appState.renamePlaylist(playlist, to: name)
                if renamed { detail?.playlist.name = name }
                return renamed
            } onCancel: {
                renameTarget = nil
            }
            .environmentObject(appState)
        }
        .sheet(item: $deleteTarget) { playlist in
            ConfirmDeletePlaylistSheet(playlist: playlist) {
                await appState.deletePlaylist(playlist)
            } onCancel: {
                deleteTarget = nil
            }
            .environmentObject(appState)
        }
        // 原先这里还有一个 `showCreatePlaylist` 的「新建歌单」sheet，
        // 但没有任何写入方 —— 纯死代码，已删。本页加歌走歌曲行的
        // 「添加到歌单…」，那个 sheet 里本来就带「新建歌单」入口。
        .alert("从歌单移除", isPresented: $showRemoveConfirm) {
            Button("取消", role: .cancel) { pendingRemoval = [] }
            Button("移除", role: .destructive) {
                let ids = pendingRemoval
                pendingRemoval = []
                Task { await removeSongs(ids) }
            }
        } message: {
            Text("确定要从这个歌单移除选中的 \(pendingRemoval.count) 首歌曲吗？")
        }
        // 写操作失败不再在这里弹 alert：MainWindow 的 WriteErrorToast
        // 已经在窗口级统一呈现 lastWriteError，两处都弹会重复报同一件事。
        // 歌单 ID 或登录态变化时重新加载
        .task(id: "\(playlistID)-\(appState.dataContextKey)") { await load() }
    }

    // MARK: - 写操作

    private func subscribePlaylist(_ subscribe: Bool) async {
        guard let playlist = detail?.playlist else { return }
        if await appState.setPlaylistSubscription(playlist, subscribe: subscribe) {
            isSubscribed = subscribe
            detail?.playlist.isSubscribed = subscribe
        }
    }

    private func removeSongs(_ ids: [String]) async {
        guard let playlist = detail?.playlist else { return }
        let token = loadToken
        let ok = await appState.modifyPlaylist(playlist, songIDs: ids, add: false)
        // 必须比对**捕获的** token：原来写的是 `loadToken == loadToken`，恒真。
        // 后果是在 A 歌单移除歌曲的请求在途时点开 B 歌单，
        // `removeAll` 会作用到 B 的曲目上，B 里同名的那一行无中生有地消失。
        guard ok, loadToken == token else { return }
        // 写成功后作废旧分页：否则仍在途的批次会把刚移除的歌追加回来。
        loadToken = UUID()
        // 曲目还没到齐：剩余分页已随旧代次作废，必须重新拉完整清单，
        // 否则列表永远停在半截，等待中的「播放全部」也不会有结果。
        guard tracksComplete, !playAllPending else {
            await load()
            return
        }
        detail?.tracks.removeAll { ids.contains($0.id) }
        detail?.totalTrackCount = max(0, (detail?.totalTrackCount ?? 0) - ids.count)
    }

    private func load() async {
        guard !playlistID.isEmpty else { return }
        if loadingPlaylistID != playlistID {
            loadingPlaylistID = playlistID
            playAllPending = false
            playAllQueueSnapshot = []
        }
        // 领取新代次并立即作废旧代次的所有在途写入
        let token = UUID()
        loadToken = token
        isLoading = true
        errorMessage = nil
        playAllError = nil
        isStreamingTracks = false
        tracksComplete = false
        // 切歌单时先清空上一个歌单的内容，避免新旧混排
        detail = nil

        let cached = await provider.cachedPlaylistTracks(id: playlistID)
        guard loadToken == token, !Task.isCancelled else { return }

        if let cached {
            // 缓存内容先上屏（瞬时可见），随后视新鲜度决定要不要校准。
            do {
                var loaded = try await provider.fetchPlaylistDetail(id: playlistID)
                guard loadToken == token, !Task.isCancelled else { return }
                loaded.tracks = cached.songs
                detail = loaded
                isLoading = false
                // 整表缓存只在分页全部成功后才写入，所以它就是完整清单 ——
                // 哪怕比 `totalTrackCount` 少几首（服务端会略去下架歌曲）。
                tracksComplete = true
                if cached.isFresh {
                    finishPendingPlayAll(cached.songs)
                }
            } catch {
                guard loadToken == token else { return }
                errorMessage = error.ctUserMessage
                playAllPending = false
                isLoading = false
                return
            }
            guard !cached.isFresh else { return }
            // 已过可信窗口（最长 10 分钟的旧清单）：静默重拉最新曲目。
            // 在校准完成前，屏幕上一直是缓存内容，不闪加载态。
            await revalidatePlaylistTracks(token: token)
            return
        }

        do {
            // 1. 先只取详情并立即渲染（标题/封面/首屏曲目），不再等全部分页结束
            let loaded = try await provider.fetchPlaylistDetail(id: playlistID)
            guard loadToken == token, !Task.isCancelled else { return }
            detail = loaded
            isLoading = false

            // 2. 其余分页并发拉取，边到边追加
            guard loaded.totalTrackCount > loaded.tracks.count,
                  loaded.totalTrackCount > 0 else {
                tracksComplete = true
                finishPendingPlayAll(loaded.tracks)
                return
            }
            isStreamingTracks = true
            // 按 id 去重：`/playlist/detail` 已经带了前若干首，而
            // `streamPlaylistTracks` 是从**第 1 页**开始发的，两边重叠。
            // 直接 append 会把同一批歌追加两遍 —— 2808 首的歌单能渲染出
            // 3808 行，「播放全部」也会把重复曲目塞进队列。
            var seenIDs = Set(loaded.tracks.map(\.id))
            var accumulated = loaded.tracks
            for try await batch in await provider.streamPlaylistTracks(
                id: playlistID,
                totalCount: loaded.totalTrackCount
            ) {
                // 每个批次提交前都要校验代次：旧歌单的迟到批次必须丢弃
                guard loadToken == token, !Task.isCancelled else { return }
                let fresh = batch.filter { seenIDs.insert($0.id).inserted }
                guard !fresh.isEmpty else { continue }
                accumulated.append(contentsOf: fresh)
                guard var current = detail else { return }
                current.tracks = accumulated
                detail = current
            }
            guard loadToken == token else { return }
            isStreamingTracks = false
            tracksComplete = true
            finishPendingPlayAll(accumulated)
        } catch {
            guard loadToken == token else { return }
            isStreamingTracks = false
            playAllPending = false
            errorMessage = error.ctUserMessage
        }
        guard loadToken == token else { return }
        isLoading = false
    }

    private func finishPendingPlayAll(_ songs: [Song]) {
        guard playAllPending else { return }
        playAllPending = false
        guard player.queue.items.map(\.id) == playAllQueueSnapshot else {
            playAllError = "等待期间播放队列已切换，已取消本次播放全部"
            return
        }
        guard !songs.isEmpty else {
            playAllError = "没有可播放的曲目"
            return
        }
        player.play(songs: songs, startAt: 0)
    }

    /// 缓存未过期时的静默校准：重拉 `playlist/detail` 与全部曲目分页，**绕过响应缓存**。
    ///
    /// 校准结果不逐页追加，而是全部到齐后一次性替换 —— 直接增量替换会让
    /// 列表先缩回首屏再逐页长回去，用户会看到明显的闪动。失败保持现状：
    /// 屏幕上还有缓存内容，不该因为后台校准失败弹错或清空。
    private func revalidatePlaylistTracks(token: UUID) async {
        do {
            let cacheGeneration = await provider.responseCacheGeneration
            let fresh = try await provider.fetchPlaylistDetail(id: playlistID, forceRefresh: true)
            guard loadToken == token, !Task.isCancelled else { return }
            // `hasTrackManifest` 才能真正区分「服务端确认已清空」与「上游偶发
            // 缺字段」。前者必须替换成空表，后者保留缓存等待下一次校准。
            guard PlaylistRevalidationPolicy.shouldReplaceCache(with: fresh) else {
                if playAllPending {
                    playAllPending = false
                    playAllError = "响应缺少曲目清单，已保留当前列表，请重试"
                }
                return
            }
            var accumulated = fresh.tracks
            var seenIDs = Set(accumulated.map(\.id))
            if fresh.totalTrackCount > accumulated.count {
                for try await batch in await provider.streamPlaylistTracks(
                    id: playlistID,
                    totalCount: fresh.totalTrackCount,
                    forceRefresh: true
                ) {
                    guard loadToken == token, !Task.isCancelled else { return }
                    let newTracks = batch.filter { seenIDs.insert($0.id).inserted }
                    guard !newTracks.isEmpty else { continue }
                    accumulated.append(contentsOf: newTracks)
                }
            }
            guard loadToken == token, !Task.isCancelled else { return }
            // 回写缓存并刷新时间戳：小歌单（详情已含全部曲目、没有分页可拉）
            // 的分支不会经过 streamPlaylistTracks 的自动落缓存，
            // 不补这一笔的话它每次进入都会重新校准。
            await provider.storePlaylistTracks(
                accumulated, for: playlistID, expectedGeneration: cacheGeneration
            )
            var updated = fresh
            updated.tracks = accumulated
            detail = updated
            tracksComplete = true
            finishPendingPlayAll(accumulated)
        } catch {
            guard loadToken == token else { return }
            if playAllPending {
                playAllPending = false
                playAllError = "刷新曲目失败，已保留当前列表，请重试"
            }
            CTLog.general.error("歌单曲目校准失败: \(CTLog.sanitize(error.localizedDescription))")
        }
    }
}
