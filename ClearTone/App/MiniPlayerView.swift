import SwiftUI

/// 迷你播放器
struct MiniPlayerView: View {
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var settings: SettingsStore
    @Environment(\.colorScheme) var colorScheme
    /// 进度条是否正在被拖动
    @State private var isDragging = false

    var body: some View {
        VStack(spacing: CTSpacing.sm) {
            // 封面与信息
            HStack(spacing: CTSpacing.md) {
                CoverImage(url: (player.currentSong ?? player.queue.currentItem?.song)?.coverURL, size: 48) {
                    RoundedRectangle(cornerRadius: CTRadius.small)
                        .fill(CTColors.overlay(for: colorScheme))
                        .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
                }
                .frame(width: 48, height: 48)
                .cornerRadius(CTRadius.small)

                VStack(alignment: .leading, spacing: 2) {
                    Text(player.currentSong?.title ?? player.queue.currentItem?.song.title ?? "未在播放")
                        .font(CTTypography.bodyMedium)
                        .lineLimit(1)
                    ArtistNameLinks(artists: player.currentSong?.artists ?? player.queue.currentItem?.song.artists ?? [])
                }

                Spacer()
            }

            // 进度条。用 observingPlaybackTime 局部订阅播放进度，拖动中只预览、
            // 抬手才提交。内容**只**放进闭包：`observingPlaybackTime` 返回的是
            // 全新视图，写在接收者位置上的内容会被丢弃（不渲染、纯死代码）。
            observingPlaybackTime(player) { currentTime in
                ProgressSlider(
                    value: Binding(
                        get: { currentTime },
                        set: { newValue in
                            isDragging ? player.previewSeek(to: newValue) : player.commitSeek(to: newValue)
                        }
                    ),
                    maximum: max(player.duration, 1),
                    buffered: player.bufferedTime,
                    onEditingChanged: { isDragging = $0 }
                )
                .frame(height: 3)
            }
            .onChange(of: isDragging) { _, dragging in
                if !dragging { player.commitSeek(to: player.currentTime) }
            }

            // 控制
            HStack {
                observingPlaybackTime(player) { _ in
                    Button(action: { player.previous() }) {
                        Image(systemName: "backward.fill")
                    }
                    .disabled(!player.canGoPrevious)
                    .accessibilityLabel(player.canRestartCurrentSong ? "从头播放" : L10n.Common.previous)
                }

                Spacer()

                Button(action: { player.togglePlayPause() }) {
                    Image(systemName: player.playbackState.isPlayIntentActive ? "pause.fill" : "play.fill")
                        .font(.title2)
                }
                .disabled(!player.canPlayOrResume)
                .accessibilityLabel(player.playbackState.isPlayIntentActive ? L10n.Common.pause : L10n.Common.play)

                Spacer()

                Button(action: { player.next() }) {
                    Image(systemName: "forward.fill")
                }
                .disabled(!player.queue.hasNext)
                .accessibilityLabel(L10n.Common.next)
            }
            .padding(.horizontal, CTSpacing.xl)
        }
        .padding(CTSpacing.md)
        .frame(width: 300)
        .background(CTColors.panel(for: colorScheme))
        // 置顶由 `MiniPlayerWindowController` 直接设 `NSWindow.level`。
        // 这里不再用 `floatingWindow`：它靠一个 `NSViewRepresentable` 在
        // `DispatchQueue.main.async` 里读 `view.window`，那个时机窗口通常还没建好，
        // 读到 nil，置顶静默失效。
    }
}
