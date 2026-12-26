import SwiftUI
import AppKit

/// 本地音乐页：扫描、导入、搜索、Finder 拖入
/// （原在 `App/MainWindow.swift`，按 P2-11 拆出）

struct LocalMusicView: View {
    @EnvironmentObject var player: PlayerController
    @Environment(\.colorScheme) var colorScheme
    @State private var localSongs: [Song] = []
    @State private var isImporting = false
    @State private var importError: String?
    @State private var retryImport: ImportKind?

    private enum ImportKind {
        case files, folder
    }
    /// 本地曲库内的筛选词。导入几千首之后没有搜索基本没法用。
    @State private var searchText = ""

    private let localProvider = LocalProvider.shared

    /// 搜索结果。匹配歌名、艺人、专辑，大小写不敏感。
    /// 空关键词时返回全部，避免每次都拷一遍大数组。
    private var filteredSongs: [Song] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return localSongs }
        return localSongs.filter { song in
            song.title.localizedCaseInsensitiveContains(keyword)
                || song.artistNames.localizedCaseInsensitiveContains(keyword)
                || (song.album?.name.localizedCaseInsensitiveContains(keyword) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CTPageHeader(title: L10n.Sidebar.local,
                             subtitle: localSongs.isEmpty ? "" : "\(localSongs.count) 首",
                             icon: "folder")
                Button("导入文件") { importFiles() }
                    .buttonStyle(.bordered)
                    .disabled(isImporting)
                Button("导入文件夹") { importFolder() }
                    .buttonStyle(.bordered)
                    .disabled(isImporting)
            }
            .padding(CTSpacing.xl)

            // 搜索。只在已有曲目时出现 —— 空曲库上放搜索框是噪音。
            if !localSongs.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索本地音乐", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Text("\(filteredSongs.count) / \(localSongs.count)")
                            .font(CTTypography.caption)
                            .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                            .monospacedDigit()
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索内容")
                    }
                }
                .padding(CTSpacing.sm)
                .background(CTColors.panel(for: colorScheme), in: RoundedRectangle(cornerRadius: CTRadius.small))
                .padding(.horizontal, CTSpacing.xl)
                .padding(.bottom, CTSpacing.sm)
            }

            if isImporting { ProgressView("正在导入…").padding(CTSpacing.md) }
            if let error = importError {
                HStack {
                    Text(error).foregroundStyle(.secondary)
                    Spacer()
                    if let retryImport {
                        Button("重试导入") { chooseImport(retryImport) }
                    }
                    Button("关闭") { importError = nil }
                }
                .padding(CTSpacing.lg)
            }
            if localSongs.isEmpty {
                EmptyStateView(icon: "folder", title: "还没有本地音乐", message: "导入音频文件或文件夹，也可以直接拖到这里")
            } else if filteredSongs.isEmpty {
                // 有曲库但搜索无结果：与「没有曲库」要区分开
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "没有匹配的歌曲",
                    message: "换个关键词试试"
                )
            } else {
                List(filteredSongs) { song in
                    SongRowView(song: song, onPlay: {
                        player.play(songs: filteredSongs, startAt: filteredSongs.firstIndex(of: song) ?? 0)
                    })
                }
            }
        }
        .background(CTColors.background(for: colorScheme))
        // 启动时恢复上次导入的本地曲库
        .task { localSongs = await localProvider.restoreLibrary() }
        // 从 Finder 直接拖音频文件/文件夹进来即可导入
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        }
    }

    private func handleDrop(_ urls: [URL]) -> Bool {
        guard !isImporting else { return false }
        let audioFiles = Self.audioFilesIn(urls)
        guard !audioFiles.isEmpty else {
            retryImport = nil
            importError = "没有找到支持的音频文件"
            return false
        }

        let folders = audioFiles.filter(\.hasDirectoryPath)
        let files = audioFiles.filter { !$0.hasDirectoryPath }
        isImporting = true
        importError = nil
        retryImport = nil
        Task {
            defer { isImporting = false }
            do {
                var report = LocalImportReport()
                for folder in folders { report.append(try await localProvider.scanDirectoryWithReport(folder)) }
                if !files.isEmpty { report.append(try await localProvider.importFilesWithReport(files)) }
                importError = Self.summary(for: report)
            } catch {
                importError = error.ctUserMessage
            }
            localSongs = await localProvider.allSongs()
        }
        return true
    }

    /// 从拖入的 URL 里挑出音频文件与文件夹。
    /// 混进来的非音频项直接丢掉 —— 否则 `importFiles` 会把它们当音频处理。
    private static func audioFilesIn(_ urls: [URL]) -> [URL] {
        urls.filter { url in
            if url.hasDirectoryPath { return true }
            return LocalAudioFormatPolicy.supports(url)
        }
    }

    private static func summary(for report: LocalImportReport) -> String {
        "已导入 \(report.songs.count) 首，跳过 \(report.skipped) 项，失败 \(report.failed) 项"
    }

    private func importFiles() { chooseImport(.files) }
    private func importFolder() { chooseImport(.folder) }

    private func chooseImport(_ kind: ImportKind) {
        guard !isImporting else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = kind == .files
        panel.canChooseDirectories = kind == .folder
        panel.canChooseFiles = kind == .files
        if kind == .files { panel.allowedContentTypes = [.audio] }
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            isImporting = true
            importError = nil
            retryImport = kind
            Task {
                defer { isImporting = false }
                do {
                    let report: LocalImportReport
                    switch kind {
                    case .files: report = try await localProvider.importFilesWithReport(panel.urls)
                    case .folder:
                        if let url = panel.url {
                            report = try await localProvider.scanDirectoryWithReport(url)
                        } else {
                            report = LocalImportReport()
                        }
                    }
                    importError = Self.summary(for: report)
                } catch {
                    importError = error.ctUserMessage
                }
                localSongs = await localProvider.allSongs()
            }
        }
    }
}
