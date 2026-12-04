import SwiftUI

/// 队列侧面板
struct QueuePanelView: View {
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme
    let width: CGFloat
    @FocusState private var closeFocused: Bool
    @State private var selectedID: QueueItem.ID?
    @State private var confirmingClear = false
    /// 拖放悬停态：拖到位必须给反馈，否则用户不知道能不能放
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.Common.queue)
                        .font(CTTypography.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(player.queue.count) 首")
                        .font(CTTypography.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("清空…") { confirmingClear = true }
                    .accessibilityLabel("清空队列")
                    .disabled(player.queue.isEmpty)
                Button {
                    appState.showQueue = false
                } label: {
                    Image(systemName: "xmark").frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help("关闭队列")
                .accessibilityLabel("关闭队列")
                .focused($closeFocused)
            }
            .padding(CTSpacing.lg)

            Divider()

            // 队列列表
            if player.queue.isEmpty {
                EmptyStateView(icon: "list.bullet", title: "队列为空", message: "添加歌曲开始播放")
            } else {
                List(selection: $selectedID) {
                    ForEach(player.queue.items) { item in
                        QueueItemRow(
                            item: item,
                            isCurrent: item.id == player.queue.currentItem?.id,
                            onPlay: { player.jumpTo(itemID: item.id) },
                            onRemove: { player.removeFromQueue(itemID: item.id) }
                        )
                        .tag(item.id)
                    }
                    .onMove { from, to in
                        // 走 controller 统一入口：保持 currentItem 稳定 + 持久化
                        player.moveQueueItems(fromOffsets: from, toOffset: to)
                    }
                }
                .listStyle(.plain)
                .onKeyPress(.return) {
                    guard let selected = selectedPlayableItem else { return .ignored }
                    player.jumpTo(itemID: selected.id)
                    return .handled
                }
                .onDeleteCommand {
                    guard let selectedID else { return }
                    player.removeFromQueue(itemID: selectedID)
                }
            }
        }
        .frame(width: width)
        .onAppear {
            selectedID = player.queue.currentItem?.id
            closeFocused = true
        }
        .onExitCommand {
            if confirmingClear { confirmingClear = false }
            else { appState.showQueue = false }
        }
        .alert("清空播放队列？", isPresented: $confirmingClear) {
            Button("取消", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("清空队列", role: .destructive) {
                guard !player.queue.isEmpty else { return }
                player.clearQueue()
            }
        } message: {
            Text("将移除队列中的 \(player.queue.count) 首歌曲，并停止播放。")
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

    private var selectedPlayableItem: QueueItem? {
        player.queue.items.first { $0.id == selectedID && $0.song.isPlayable }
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

                ArtistNameLinks(artists: item.song.artists)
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
