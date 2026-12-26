import SwiftUI

/// 队列侧面板
struct QueuePanelView: View {
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme
    let width: CGFloat
    @FocusState private var closeFocused: Bool
    @State private var selectedID: QueueItem.ID?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var locateRequest = 0
    @State private var confirmingClear = false
    @State private var clearSnapshot: [QueueItem] = []
    /// 拖放悬停态：拖到位必须给反馈，否则用户不知道能不能放
    @State private var isDropTargeted = false

    var body: some View {
        let rows = QueueSearch.matches(in: player.queue.items, query: query)
        let filtering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.Common.queue)
                        .font(CTTypography.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    if !player.queue.isEmpty {
                        Group {
                            if filtering {
                                Text("匹配 \(rows.count) / \(player.queue.count) 首")
                            } else if player.queue.currentItem != nil {
                                Text("当前 \(player.queue.currentIndex + 1) / \(player.queue.count) 首")
                            } else {
                                Text("\(player.queue.count) 首")
                            }
                        }
                        .font(CTTypography.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !player.queue.isEmpty {
                    Button {
                        query = ""
                        searchFocused = false
                        locateRequest += 1
                    } label: {
                        Image(systemName: "scope").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(player.queue.currentItem == nil)
                    .help(filtering ? "清除筛选并定位当前曲目" : "定位当前曲目")
                    .accessibilityLabel("定位当前曲目")
                    Button("清空…") {
                        clearSnapshot = player.queue.items
                        confirmingClear = true
                    }
                    .accessibilityLabel("清空播放队列")
                    .disabled(filtering)
                }
                Button {
                    appState.showQueue = false
                } label: {
                    Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("关闭播放队列")
                .accessibilityLabel("关闭播放队列")
                .focused($closeFocused)
            }
            .padding(CTSpacing.lg)

            if !player.queue.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("歌曲、歌手或专辑", text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onReceive(NotificationCenter.default.publisher(for: .cleartoneFocusQueueSearch)) { _ in
                            searchFocused = true
                        }
                        .accessibilityLabel("搜索播放队列")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("清除搜索内容")
                    }
                }
                .padding(CTSpacing.sm)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, CTSpacing.lg)
                .padding(.bottom, CTSpacing.sm)
            }
            Divider()

            // 队列列表
            if player.queue.isEmpty {
                EmptyStateView(icon: "list.bullet", title: "播放队列为空", message: "播放歌曲或歌单后会显示在这里")
            } else if rows.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲", message: "试试其他歌名、歌手或专辑")
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selectedID) {
                        ForEach(rows) { item in
                            QueueItemRow(
                                item: item,
                                isCurrent: item.id == player.queue.currentItem?.id,
                                onPlay: { player.jumpTo(itemID: item.id) },
                                onRemove: { player.removeFromQueue(itemID: item.id) }
                            )
                            .tag(item.id)
                            .moveDisabled(filtering)
                        }
                        .onMove { from, to in
                            guard !filtering, player.queue.items == rows else { return }
                            // 走 controller 统一入口：保持 currentItem 稳定 + 持久化
                            player.moveQueueItems(fromOffsets: from, toOffset: to)
                        }
                    }
                    .listStyle(.plain)
                    .onKeyPress(.return) {
                        guard let selected = rows.first(where: { $0.id == selectedID && $0.song.isPlayable }) else { return .ignored }
                        player.jumpTo(itemID: selected.id)
                        return .handled
                    }
                    .onDeleteCommand {
                        guard let selectedID, rows.contains(where: { $0.id == selectedID }) else { return }
                        player.removeFromQueue(itemID: selectedID)
                    }
                    .task(id: locateRequest) {
                        guard query.isEmpty, let id = player.queue.currentItem?.id else { return }
                        selectedID = id
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
        .frame(width: width)
        .onAppear {
            selectedID = player.queue.currentItem?.id
            closeFocused = true
        }
        .onChange(of: query) { _, text in
            if !text.isEmpty { selectedID = nil }
        }
        .onChange(of: player.queue.items) { _, items in
            if items.isEmpty { query = "" }
            if confirmingClear && items != clearSnapshot { confirmingClear = false }
        }
        .onChange(of: confirmingClear) { _, showing in
            if !showing { clearSnapshot = [] }
        }
        .onExitCommand {
            if confirmingClear { confirmingClear = false }
            else if !query.isEmpty { query = "" }
            else { appState.showQueue = false }
        }
        .alert("清空播放队列？", isPresented: $confirmingClear, presenting: clearSnapshot) { snapshot in
            Button("取消", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("清空队列", role: .destructive) {
                player.clearQueue(ifMatching: snapshot)
            }
        } message: { snapshot in
            Text("将移除队列中的 \(snapshot.count) 首歌曲，并停止播放。")
        }
        .background(CTColors.panel(for: colorScheme))
        // 拖到位时整块高亮 + 描边，让「松手就入队」这件事有预期
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 0)
                    .strokeBorder(CTColors.accent(for: colorScheme), lineWidth: 2)
            }
        }
        .dropDestination(for: SongTransfer.self) { items, _ in
            let pool = player.queue.items.map(\.song) + player.recentlyPlayed
            let resolved = SongTransfer.resolveSongs(items, pool: pool)
            guard !resolved.isEmpty else { return false }
            player.appendToQueue(resolved)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }
}

struct QueueItemRow: View {
    let item: QueueItem
    let isCurrent: Bool
    let onPlay: () -> Void
    let onRemove: () -> Void
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        HStack(spacing: CTSpacing.sm) {
            // 当前播放指示
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(CTColors.accent(for: colorScheme))
                    .frame(width: 16)
                    .accessibilityLabel("当前曲目")
            } else {
                Spacer().frame(width: 16)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.song.title)
                    .font(CTTypography.bodyMedium)
                    .foregroundStyle(
                        isCurrent ? CTColors.accent(for: colorScheme) :
                        (item.song.isPlayable ? CTColors.textPrimary(for: colorScheme) : CTColors.textSecondary(for: colorScheme))
                    )
                    .lineLimit(1)

                if !item.song.isPlayable {
                    Text(item.song.unavailableReason ?? "不可播放")
                        .font(CTTypography.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if item.song.artists.isEmpty, let album = item.song.album {
                    Text(album.name).font(CTTypography.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    ArtistNameLinks(artists: item.song.artists)
                }
            }

            Spacer()

            Button(action: onRemove) {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("从队列移除")
            .accessibilityLabel("从队列移除：\(item.song.title)")

        }
        .padding(.vertical, CTSpacing.xs)
        .contentShape(Rectangle())
        // 双击播放，与其它歌曲列表一致（单击留给右键菜单与选中）
        .onTapGesture(count: 2) { if item.song.isPlayable { onPlay() } }
        .contextMenu {
            Button("播放", action: onPlay).disabled(!item.song.isPlayable)
            Button("从队列移除", action: onRemove)
        }
    }
}
