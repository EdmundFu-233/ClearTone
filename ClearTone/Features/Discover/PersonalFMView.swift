import SwiftUI

/// 私人 FM。
///
/// 网易云的「私人 FM」是一个无尽的流：每次给 3 首，播到最后一首时再要 3 首。
/// 状态与自动续拉都在 `PersonalFMSession`，离开本页后仍然有效。
struct PersonalFMView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme

    @ObservedObject private var session = PersonalFMSession.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CTPageHeader(
                    title: "私人 FM",
                    subtitle: "根据你的听歌口味连续推荐",
                    icon: "waveform.badge.magnifyingglass"
                )
                Spacer()
                HStack(spacing: CTSpacing.md) {
                    if !session.songs.isEmpty {
                        Button {
                            session.play(startAt: 0)
                        } label: {
                            Label("从头播放", systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                    if appState.canPerformWrite {
                        Button {
                            Task { await session.reload() }
                        } label: {
                            Label("换一批", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(session.isLoading)
                    }
                }
            }
            .padding(CTSpacing.xl)

            if !appState.canPerformWrite {
                LoginRequiredView(title: "登录后收听私人 FM", message: "根据你的听歌口味连续推荐歌曲")
            } else if session.isLoading && session.songs.isEmpty {
                ProgressView("加载中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = session.errorMessage {
                ErrorView(message: error) { Task { await session.reload() } }
            } else if session.songs.isEmpty {
                EmptyStateView(icon: "waveform", title: "还没有推荐歌曲", message: "点按「换一批」获取推荐")
            } else {
                List {
                    ForEach(session.songs) { song in
                        SongRowView(song: song) {
                            session.play(startAt: session.songs.firstIndex(of: song) ?? 0)
                        }
                    }
                    if let error = session.appendError {
                        Text(error)
                            .font(CTTypography.caption)
                            .foregroundStyle(.orange)
                    }
                    if session.isLoading {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                    } else {
                        Button {
                            Task { await session.loadMore() }
                        } label: {
                            Label("再来 3 首", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(CTColors.background(for: colorScheme))
        .task(id: appState.dataContextKey) {
            guard appState.canPerformWrite else { return }
            await session.open(contextKey: appState.dataContextKey)
        }
    }
}
