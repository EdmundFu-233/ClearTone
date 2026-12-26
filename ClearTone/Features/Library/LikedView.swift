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
            LoginRequiredView(title: "登录后查看喜欢的音乐", message: "与网易云音乐账号中的红心歌曲保持同步")
        } else {
            if let error = appState.likedSongsLoadError {
                LibraryLoadError(message: error) { await appState.loadLikedSongs(force: true) }
            }
            if songs.isEmpty {
                if appState.isLoadingLikedSongs {
                    ProgressView("正在加载喜欢的音乐…").frame(maxHeight: .infinity)
                } else if appState.likedSongsLoadError == nil {
                    EmptyStateView(icon: "heart", title: "还没有喜欢的歌曲", message: "点按歌曲旁的心形图标，即可添加到这里")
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
