import XCTest
@testable import ClearTone

final class LocalAudioImportTests: XCTestCase {
    func testFormatPolicyMatchesNativeImportBoundary() {
        for ext in ["mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "alac", "caf", "m4b"] {
            XCTAssertTrue(LocalAudioFormatPolicy.supports(URL(fileURLWithPath: "fixture.\(ext)")), ext)
        }
        for ext in ["ogg", "opus", "txt", ""] {
            XCTAssertFalse(LocalAudioFormatPolicy.supports(URL(fileURLWithPath: "fixture.\(ext)")), ext)
        }
    }

    func testFileAndDirectoryImportsReportSuccessSkippedAndFailedCounts() async throws {
        await DemoAudioGenerator.ensureFiles()
        let fixture = DemoAudioGenerator.directory().appendingPathComponent("tone_440.wav")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            throw XCTSkip("测试音频生成失败")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let wav = root.appendingPathComponent("playable.wav")
        let caf = root.appendingPathComponent("playable.caf")
        let ogg = root.appendingPathComponent("unsupported.ogg")
        try FileManager.default.copyItem(at: fixture, to: wav)
        try FileManager.default.copyItem(at: fixture, to: caf)
        try Data("not an audio stream".utf8).write(to: ogg)

        let fileProvider = LocalProvider()
        let files = try await fileProvider.importFilesWithReport([wav, wav, ogg])
        XCTAssertEqual(files.songs.count, 1)
        XCTAssertEqual(files.skipped, 2, "重复项与不支持的 Ogg 都应计入跳过")
        XCTAssertEqual(files.failed, 0)

        // 新实例会先恢复磁盘上的曲库，清掉上一步的结果才能单独统计目录扫描
        PersistenceStore.shared.saveLocalLibrary([])
        let directoryProvider = LocalProvider()
        let directory = try await directoryProvider.scanDirectoryWithReport(root)
        XCTAssertEqual(directory.songs.count, 2, "同一内容即使使用 CAF 扩展名也应按真实音频解析")
        XCTAssertEqual(directory.skipped, 1)
        XCTAssertEqual(directory.failed, 0)
    }
}
