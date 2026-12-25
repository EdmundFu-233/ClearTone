import XCTest

/// 本地曲库导入去重。
///
/// `contains` 只检查已入库的 `importedSongs`，不看本次调用里已收下的，
/// 于是同一批里出现重复路径（或目录遍历同时给出符号链接与目标）会导入两次。
@MainActor
final class LocalProviderTests: XCTestCase {

    func testImportDeduplicatesWithinBatch() async throws {
        await DemoAudioGenerator.ensureFiles()
        let fileURL = DemoAudioGenerator.directory().appendingPathComponent("tone_440.wav")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw XCTSkip("测试音频生成失败")
        }

        PersistenceStore.shared.saveLocalLibrary([])
        let provider = LocalProvider()
        let imported = try await provider.importFiles([fileURL, fileURL, fileURL])

        XCTAssertEqual(imported.count, 1, "同一批内的重复路径只应导入一次")
        let all = await provider.allSongs()
        XCTAssertEqual(all.count, 1)
    }

    private func makeAudio(_ name: String) async throws -> URL {
        await DemoAudioGenerator.ensureFiles()
        let source = DemoAudioGenerator.directory().appendingPathComponent("tone_440.wav")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("测试音频生成失败") }
        let target = PersistenceStore.storageRoot.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    /// 外接硬盘没插时导入别的歌，不能把硬盘上那些歌的记录抹掉。
    func testImportKeepsUnavailablePaths() async throws {
        defer { PersistenceStore.shared.saveLocalLibrary([]) }
        let file = try await makeAudio("import-keeps.wav")
        let offline = ["/Volumes/CTUnplugged/a.flac", "/Volumes/CTUnplugged/b.flac"]
        PersistenceStore.shared.saveLocalLibrary(offline)
        let provider = LocalProvider()
        let restored = await provider.restoreLibrary()
        XCTAssertTrue(restored.isEmpty)
        _ = try await provider.importFiles([file])
        XCTAssertEqual(Set(PersistenceStore.shared.loadLocalLibrary()), Set(offline + [file.path]))
    }

    /// 还没恢复就导入：旧曲库必须先并进来，而不是被新列表覆盖。
    func testImportBeforeRestoreMergesSavedLibrary() async throws {
        defer { PersistenceStore.shared.saveLocalLibrary([]) }
        let old = try await makeAudio("import-old.wav")
        let new = try await makeAudio("import-new.wav")
        PersistenceStore.shared.saveLocalLibrary([old.path])
        let provider = LocalProvider()
        async let restored = provider.restoreLibrary()
        _ = try await provider.importFiles([new])
        _ = await restored
        let songs = await provider.allSongs()
        XCTAssertEqual(Set(songs.compactMap { $0.localFileURL?.path }), [old.path, new.path])
        XCTAssertEqual(Set(PersistenceStore.shared.loadLocalLibrary()), [old.path, new.path])
    }

    /// 目录还在、文件没了 = 真的删了，不留幽灵记录。
    func testDeletedFileIsForgotten() async throws {
        defer { PersistenceStore.shared.saveLocalLibrary([]) }
        let file = try await makeAudio("import-kept.wav")
        let gone = PersistenceStore.storageRoot.appendingPathComponent("gone.wav").path
        PersistenceStore.shared.saveLocalLibrary([gone])
        _ = try await LocalProvider().importFiles([file])
        XCTAssertEqual(PersistenceStore.shared.loadLocalLibrary(), [file.path])
    }
}
