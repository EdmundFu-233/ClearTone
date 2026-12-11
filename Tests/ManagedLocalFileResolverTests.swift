import XCTest
@testable import ClearTone

@MainActor
final class ManagedLocalFileResolverTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PersistenceStore.shared.saveSetting([Song](), forKey: "mobileLocalSongs")
        PersistenceStore.shared.saveRecentSongs([])
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func song(_ id: String, url: URL) -> Song {
        Song(id: id, title: id, artists: [], duration: 12, source: .local, localFileURL: url)
    }

    func testManagedURLMovesToNewContainerAndPreservesQueueIdentity() throws {
        let oldDirectory = root.appendingPathComponent("OldContainer/LocalAudio")
        let newDirectory = root.appendingPathComponent("NewContainer/LocalAudio")
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".wav"
        let old = oldDirectory.appendingPathComponent(name)
        let new = newDirectory.appendingPathComponent(name)
        try Data([0, 1, 2]).write(to: old)
        try FileManager.default.moveItem(at: old, to: new)

        let itemID = UUID()
        let addedAt = Date(timeIntervalSince1970: 123)
        let original = QueueItem(id: itemID, song: song("local-stable", url: old), addedAt: addedAt)
        let resolved = ManagedLocalFileResolver.resolve([original], managedDirectory: newDirectory)

        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].id, itemID)
        XCTAssertEqual(resolved[0].addedAt, addedAt)
        XCTAssertEqual(resolved[0].song.id, "local-stable")
        XCTAssertEqual(resolved[0].song.localFileURL, new)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved[0].song.localFileURL!.path))
    }

    func testExternalAndTemporarilyUnavailableFilesAreNotDiscarded() throws {
        let external = root.appendingPathComponent("External/song.mp3")
        let oldManaged = root.appendingPathComponent("Old/LocalAudio/missing.m4a")
        let newDirectory = root.appendingPathComponent("New/LocalAudio")
        let externalSong = song("external", url: external)
        let missing = song("missing", url: oldManaged)

        XCTAssertEqual(ManagedLocalFileResolver.resolve(externalSong, managedDirectory: newDirectory), externalSong)
        let resolved = ManagedLocalFileResolver.resolve(missing, managedDirectory: newDirectory)
        XCTAssertEqual(resolved.id, missing.id)
        XCTAssertEqual(resolved.localFileURL, newDirectory.appendingPathComponent("missing.m4a"))
    }

    func testRecentSongsAndMobileLibraryUseCurrentManagedDirectory() throws {
        let managed = ManagedLocalFileResolver.currentDirectory
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let oldDirectory = root.appendingPathComponent("Previous/LocalAudio")
        let available = song("available", url: oldDirectory.appendingPathComponent("available.wav"))
        let unavailable = song("unavailable", url: oldDirectory.appendingPathComponent("later.m4a"))
        try Data([1, 2, 3]).write(to: managed.appendingPathComponent("available.wav"))

        PersistenceStore.shared.saveRecentSongs([available, unavailable])
        let recent = PersistenceStore.shared.loadRecentSongs()
        XCTAssertEqual(recent.map(\.id), ["available", "unavailable"])
        XCTAssertEqual(recent[0].localFileURL, managed.appendingPathComponent("available.wav"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent[0].localFileURL!.path))

        PersistenceStore.shared.saveSetting([available, unavailable], forKey: "mobileLocalSongs")
        let library = MobileLocalLibrary()
        XCTAssertEqual(library.songs.map(\.id), ["available", "unavailable"])
        XCTAssertTrue(library.songs[0].isPlayable)
        XCTAssertFalse(library.songs[1].isPlayable, "暂不可访问只禁用播放，不能删掉资料库条目")
        try? FileManager.default.removeItem(at: managed.appendingPathComponent("available.wav"))
    }
}
