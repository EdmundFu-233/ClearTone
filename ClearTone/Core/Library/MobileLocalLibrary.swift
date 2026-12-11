import Foundation
import AVFoundation
import Combine

struct MobileLocalImportSummary {
    var imported = 0
    var skipped = 0
    var failures: [String] = []
}

@MainActor
final class MobileLocalLibrary: ObservableObject {
    @Published private(set) var songs: [Song]
    private let directory: URL
    init() {
        // 用局部常量，避免闭包在 `songs` 初始化完成前捕获 self
        let dir = PersistenceStore.storageRoot.appendingPathComponent("LocalAudio", isDirectory: true)
        directory = dir
        let stored = PersistenceStore.shared.loadSetting(forKey: "mobileLocalSongs", as: [Song].self) ?? []
        // App 更新后容器路径可能变化，按受控文件名重建 URL。找不到文件时保留条目：
        // 数据保护未就绪、外部卷暂时不可用都可能让 fileExists 暂时为 false，
        // 静默 compactMap 会把可恢复的资料库条目变成永久丢失。
        songs = ManagedLocalFileResolver.resolve(stored, managedDirectory: dir).map { song in
            var restored = song
            if let url = song.localFileURL {
                restored.isPlayable = FileManager.default.fileExists(atPath: url.path)
            }
            return restored
        }
    }
    func importFiles(_ urls: [URL]) async -> MobileLocalImportSummary {
        var summary = MobileLocalImportSummary()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            summary.failures = urls.map { "\($0.lastPathComponent)：\(error.ctUserMessage)" }
            return summary
        }

        // 同一批里出现重复来源路径时只导入一次。复制大文件在后台执行，
        // security-scoped 权限则一直持有到复制与时长读取全部完成。
        var seen = Set<String>()
        var imported: [Song] = []
        for url in urls {
            guard seen.insert(url.standardizedFileURL.path).inserted else {
                summary.skipped += 1
                continue
            }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let id = UUID().uuidString
            let destination = directory.appendingPathComponent(id + "." + url.pathExtension)
            do {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.copyItem(at: url, to: destination)
                }.value
                let asset = AVURLAsset(url: destination)
                let duration = (try? await asset.load(.duration).seconds) ?? 0
                imported.append(Song(id: "local-" + id, title: url.deletingPathExtension().lastPathComponent,
                                     artists: [Artist(id: "local", name: "本地音乐")], duration: duration.isFinite ? duration : 0,
                                     source: .local, localFileURL: destination))
                summary.imported += 1
            } catch {
                summary.failures.append("\(url.lastPathComponent)：\(error.ctUserMessage)")
                try? FileManager.default.removeItem(at: destination)
            }
        }
        // 一批只编码并落盘一次；部分失败不会撤销已经成功的导入。
        if !imported.isEmpty {
            songs.append(contentsOf: imported)
            PersistenceStore.shared.saveSetting(songs, forKey: "mobileLocalSongs")
        }
        return summary
    }
}
