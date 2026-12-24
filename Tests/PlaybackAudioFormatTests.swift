import AVFoundation
import XCTest

@MainActor
final class PlaybackAudioFormatTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/Playback")

    func testAudioTracksIdentifyMP3FLACAACAndALAC() async throws {
        for (filename, codec) in [("tone-mp3.mp3", "MP3"), ("tone-flac.flac", "FLAC"),
                                  ("tone-aac.m4a", "AAC"), ("tone-alac.m4a", "ALAC")] {
            let asset = AVURLAsset(url: Self.fixtures.appendingPathComponent(filename))
            let metadata = await PlaybackAudioFormat.inspect(asset)
            XCTAssertEqual(metadata?.codec, codec, filename)
            XCTAssertGreaterThan(try XCTUnwrap(metadata?.sampleRate), 0, filename)
        }
    }

    func testDownloadSniffsContentWithoutTrustingExtension() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let misleading = dir.appendingPathComponent("flac.mp3")
        let noExtension = dir.appendingPathComponent("m4a")
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent("tone-flac.flac"), to: misleading)
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent("tone-alac.m4a"), to: noExtension)
        XCTAssertEqual(try AudioCacheManager.downloadFileExtension(misleading, mimeType: "audio/mpeg"), "flac")
        XCTAssertEqual(try AudioCacheManager.downloadFileExtension(noExtension, mimeType: nil), "m4a")
    }

    func testRealM4AExportMeasuresOutputAndAVPlayerReplaysIt() async throws {
        let input = Self.fixtures.appendingPathComponent("tone-flac.flac")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await AudioCacheManager.exportM4A(input: input, output: output)
        XCTAssertGreaterThan(result.sizeBytes, 0)
        XCTAssertGreaterThan(try XCTUnwrap(result.bitrateKbps), 0)
        let metadata = await PlaybackAudioFormat.inspect(AVURLAsset(url: output))
        XCTAssertEqual(metadata?.codec, "AAC")
        let player = AVPlayer(url: output)
        player.isMuted = true
        player.play()
        defer { player.pause() }
        for _ in 0..<200 {
            if player.currentTime().seconds > 0.1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(player.currentTime().seconds, 0.1)
    }

    func testLateProbeCannotReplaceNewTrackCodec() async throws {
        let oldGate = ManualGate()
        let start = expectation(description: "old probe entered")
        let resolved = expectation(description: "old probe returned")
        let oldURL = Self.fixtures.appendingPathComponent("tone-flac.flac")
        let newURL = Self.fixtures.appendingPathComponent("tone-alac.m4a")
        let player = PlayerController(inspectAudio: { asset, track in
            if (asset as? AVURLAsset)?.url == oldURL {
                start.fulfill()
                await oldGate.wait()
                resolved.fulfill()
                return PlaybackAudioFormat.Metadata(codec: "FLAC", bitrateKbps: 900)
            }
            return await PlaybackAudioFormat.inspect(asset, track: track)
        }, connectToSystem: false)
        defer { player.clearQueue(); oldGate.open() }
        player.play(song: Song(id: "old-codec", title: "old", artists: [], source: .local, localFileURL: oldURL))
        await fulfillment(of: [start], timeout: 3)
        player.play(song: Song(id: "new-codec", title: "new", artists: [], source: .local, localFileURL: newURL))
        player.pause()
        for _ in 0..<200 {
            if player.actualQuality?.codec == "ALAC" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.actualQuality?.codec, "ALAC")
        oldGate.open()
        await fulfillment(of: [resolved], timeout: 3)
        await Task.yield()
        XCTAssertEqual(player.actualQuality?.codec, "ALAC")
        XCTAssertEqual(player.sourceURL, newURL)
        XCTAssertEqual(player.playbackState, .paused(songID: "new-codec"))
    }
}
