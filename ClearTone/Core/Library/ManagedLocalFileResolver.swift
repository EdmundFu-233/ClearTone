import Foundation

/// 解析 App 自己管理的本地音频文件。
///
/// iOS 的 Application Support 容器路径可能在恢复备份、迁移或重装后改变。
/// 快照里保存的绝对 URL 因此只是旧位置的线索；受管文件名才是稳定标识。
/// 非受管文件（例如 macOS 用户从 Finder 选择的音频）必须原样保留。
enum ManagedLocalFileResolver {
    static let directoryName = "LocalAudio"

    static var currentDirectory: URL {
        PersistenceStore.storageRoot.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func resolve(_ song: Song, managedDirectory: URL? = nil) -> Song {
        guard song.source == .local, let original = song.localFileURL,
              original.deletingLastPathComponent().lastPathComponent == directoryName else {
            return song
        }
        let directory = managedDirectory ?? currentDirectory
        var resolved = song
        resolved.localFileURL = directory.appendingPathComponent(original.lastPathComponent)
        return resolved
    }

    static func resolve(_ songs: [Song], managedDirectory: URL? = nil) -> [Song] {
        songs.map { resolve($0, managedDirectory: managedDirectory) }
    }

    /// 只替换歌曲 URL，队列条目 UUID、加入时间、顺序均由调用方原样保留。
    static func resolve(_ items: [QueueItem], managedDirectory: URL? = nil) -> [QueueItem] {
        items.map { item in
            var resolved = item
            resolved.song = resolve(item.song, managedDirectory: managedDirectory)
            return resolved
        }
    }
}
