import SwiftUI

/// 我喜欢页
/// （原在 `App/MainWindow.swift`，按 P2-11 拆出）

struct LikedView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var player: PlayerController
    @Environment(\.colorScheme) var colorScheme

    private var songs: [Song] { appState.likedSongs }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CTPageHeader(title: "喜欢的音乐", subtitle: songs.isEmpty ? "" : "\(songs.count) 首", icon: "heart.fill")
                if !songs.isEmpty {
                    Button { player.play(songs: songs, startAt: 0) } label: {
                        Label("播放全部", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            .padding(CTSpacing.xl)

            LikedSongsContent()
        }
        .background(CTColors.background(for: colorScheme))
        .task(id: appState.dataContextKey) { await appState.loadLikedSongs() }
    }

}

struct LikedSongsContent: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var player: PlayerController

    var body: some View {
        let songs = appState.likedSongs
        if !appState.isLoggedIn {
            LoginRequiredView(feature: "喜欢的音乐")
        } else {
            if let error = appState.likedSongsLoadError {
                LibraryLoadError(message: error) { await appState.loadLikedSongs(force: true) }
            }
            if songs.isEmpty {
                if appState.isLoadingLikedSongs {
                    ProgressView("正在加载喜欢的音乐…").frame(maxHeight: .infinity)
                } else if appState.likedSongsLoadError == nil {
                    EmptyStateView(icon: "heart", title: "暂无收藏", message: "喜欢的歌曲会出现在这里")
                } else {
                    Spacer()
                }
            } else {
                List(songs) { song in
                    SongRowView(song: song) {
                        player.play(songs: songs, startAt: songs.firstIndex(of: song) ?? 0)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }
}

struct LibraryLoadError: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("重试") { Task { await retry() } }
        }.padding(.horizontal, CTSpacing.lg).padding(.vertical, CTSpacing.sm)
    }
}
