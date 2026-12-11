import Foundation

/// 拖入、文件选择与目录扫描共用的本地音频格式判定。
///
/// AVFoundation 原生支持 CAF 与带 AAC/ALAC 音频的 M4B；Ogg/Opus 不能仅凭
/// 扩展名承诺可播，因此不会在入口收下后再被 Provider 静默丢弃。
enum LocalAudioFormatPolicy {
    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "alac", "caf", "m4b"
    ]

    static func supports(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }
}

struct LocalImportReport {
    var songs: [Song] = []
    var skipped = 0
    var failed = 0

    mutating func append(_ other: LocalImportReport) {
        songs.append(contentsOf: other.songs)
        skipped += other.skipped
        failed += other.failed
    }
}
