import SwiftUI
import UniformTypeIdentifiers

struct IOSLibraryView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var player: PlayerController
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var local = MobileLocalLibrary()
    @State private var importing = false
    @State private var importError: String?
    @State private var importTitle = "导入失败"
    @State private var creating = false
    @State private var name = ""
    var body: some View {
        List {
            Section {
                let accountLayout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                    : AnyLayout(HStackLayout(spacing: 14))
                accountLayout {
                    if let account = appState.account, appState.isLoggedIn {
                        IOSCover(url: account.avatarURL, size: 56, cornerRadius: 28)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(account.nickname).font(.title3.bold())
                            Text(account.isVIP ? "网易云 VIP" : "网易云音乐").font(.subheadline).foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: "person.crop.circle.fill").font(.system(size: 48)).foregroundStyle(IOSTheme.accent).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("未登录").font(.title3.bold())
                            Text("登录后同步喜欢的音乐和歌单").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        Button("登录") { appState.isLoginPresented = true }
                            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                            .accessibilityLabel("登录网易云音乐")
                    }
                }.padding(.vertical, 10)
            }
            Section("我的音乐") {
                if appState.isLoggedIn {
                    if appState.isLoadingLikedSongs && appState.likedSongs.isEmpty {
                        ProgressView("正在加载喜欢的音乐…")
                    }
                    if let error = appState.likedSongsLoadError {
                        IOSFailure(message: error) { Task { await appState.loadLikedSongs(force: true) } }
                    }
                    NavigationLink { IOSSongListView(title: "喜欢的音乐", songs: appState.likedSongs) } label: {
                        libraryItem("喜欢的音乐", subtitle: "\(appState.likedSongs.count) 首", icon: "heart.fill", color: .pink)
                    }
                } else {
                    Button { appState.isLoginPresented = true } label: { libraryItem("喜欢的音乐", subtitle: "登录后查看", icon: "heart.fill", color: .pink) }.buttonStyle(.plain)
                }
                NavigationLink { IOSSongListView(title: "最近播放", songs: player.recentlyPlayed) } label: {
                    libraryItem("最近播放", subtitle: player.recentlyPlayed.isEmpty ? "还没有播放记录" : "\(player.recentlyPlayed.count) 首", icon: "clock.fill", color: .orange)
                }
                NavigationLink { IOSSongListView(title: "本地音乐", songs: local.songs) } label: {
                    libraryItem("本地音乐", subtitle: local.songs.isEmpty ? "还没有导入歌曲" : "\(local.songs.count) 首 · 可离线播放", icon: "folder.fill", color: IOSTheme.accent)
                }
                Button { importing = true } label: { Label("从「文件」导入音乐", systemImage: "plus.circle.fill").font(.subheadline.weight(.semibold)).frame(minHeight: 44) }
            }
            if appState.isLoggedIn {
                Section {
                    if appState.isLoadingUserPlaylists && appState.userPlaylists.isEmpty { ProgressView("正在加载歌单…") }
                    if let error = appState.userPlaylistsLoadError {
                        IOSFailure(message: error) { Task { await appState.loadUserPlaylists() } }
                    }
                    ForEach(appState.userPlaylists) { IOSPlaylistRow(playlist: $0) }
                    if appState.userPlaylists.isEmpty, !appState.isLoadingUserPlaylists, appState.userPlaylistsLoadError == nil {
                        Text("还没有创建歌单").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    if appState.canPerformWrite { Button("新建歌单", systemImage: "plus.circle.fill") { creating = true } }
                } header: { Text("我的歌单 · \(appState.userPlaylists.count)") }
            }
        }
        .navigationTitle("资料库")
        .task(id: appState.dataContextKey) { await appState.loadUserPlaylists() }
        .refreshable { await appState.loadLikedSongs(force: true); await appState.loadUserPlaylists(forceRefresh: true) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            Task {
                do {
                    let urls = try result.get()
                    let summary = await local.importFiles(urls)
                    if !summary.failures.isEmpty {
                        importTitle = summary.imported > 0 ? "部分歌曲未导入" : "导入失败"
                        importError = "已导入 \(summary.imported) 首，跳过 \(summary.skipped) 首，失败 \(summary.failures.count) 首。\n"
                            + summary.failures.joined(separator: "\n")
                    } else {
                        importError = nil
                    }
                } catch {
                    importTitle = "导入失败"
                    importError = error.ctUserMessage
                }
            }
        }
        .alert(importTitle, isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) { Button("好") { importError = nil } } message: { Text(importError ?? "") }
        .alert("新建歌单", isPresented: $creating) {
            TextField("歌单名称", text: $name)
            Button("取消", role: .cancel) { name = "" }
            Button("创建") {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines); name = ""
                Task { _ = await appState.createPlaylist(name: title, isPrivate: false) }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private func libraryItem(_ title: String, subtitle: String, icon: String, color: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(color).frame(width: 48, height: 48)
                .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 14)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4).accessibilityElement(children: .combine)
    }
}
