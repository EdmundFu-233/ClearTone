import XCTest

private actor PlaybackEndpointStub {
    private var requests: [String: Int] = [:]
    private(set) var probes: [URL] = []
    var gate: ManualGate?
    var started: XCTestExpectation?

    func holdFirstRequest(on gate: ManualGate, started: XCTestExpectation) {
        self.gate = gate
        self.started = started
    }

    func request(path: String, query: [String: String], cookie: String?) async throws -> Data {
        if path == "/song/url/match" { return Data(#"{"code":200,"data":null}"#.utf8) }
        XCTAssertEqual(path, "/song/url/v1")
        let id = query["id"] ?? ""
        let key = "\(id)-\(query["level"] ?? "")-\(cookie ?? "")"
        requests[key, default: 0] += 1
        let count = requests[key, default: 0]
        if id == "holding", count == 1, let gate {
            started?.fulfill()
            await gate.wait()
        }
        switch id {
        case "timeout" where requests[key] == 1: throw MusicError.requestTimeout
        case "cancelled": throw MusicError.cancelled
        case "denied": return Data(#"{"code":200,"data":[{"code":-110,"url":null}]}"#.utf8)
        case "auth": return Data(#"{"code":403}"#.utf8)
        case "rate": return Data(#"{"code":429}"#.utf8)
        case "server": return Data(#"{"code":503}"#.utf8)
        case "mp3": return Data(#"{"code":200,"data":[{"code":200,"url":"https://audio.example/song","type":"mp3","encodeType":"flac"}]}"#.utf8)
        case "expired" where count == 1: return Data(#"{"code":200,"data":[{"code":200,"url":"https://audio.example/expired","type":"mp3"}]}"#.utf8)
        case "wrong": return Data(#"{"code":200,"data":[{"code":200,"url":"https://audio.example/song.flac","type":"m4a"}]}"#.utf8)
        default:
            let url = "https://audio.example/\(key)/\(count)"
            return Data(#"{"code":200,"data":[{"code":200,"url":"\#(url)","type":"flac"}]}"#.utf8)
        }
    }

    func probe(_ request: URLRequest) throws -> Int? {
        let url = try XCTUnwrap(request.url)
        probes.append(url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-0")
        return url.lastPathComponent == "expired" ? 403 : 206
    }

    var totalRequests: Int { requests.values.reduce(0, +) }
}

final class NeteasePlaybackURLTests: XCTestCase {
    private func makeProvider(
        _ stub: PlaybackEndpointStub, cookie: @escaping @Sendable () -> String = { "test-account" }
    ) -> NeteaseProvider {
        NeteaseProvider(playbackTransport: .init(cookie: cookie, request: { path, query, cookie in
            try await stub.request(path: path, query: query, cookie: cookie)
        }, probe: { request in try await stub.probe(request) }))
    }

    func testRefreshOnlyInvalidatesRequestedSongAndQuality() async throws {
        let stub = PlaybackEndpointStub()
        let provider = makeProvider(stub)
        let old = try await provider.fetchPlayableURL(songID: "a", quality: .lossless)
        let other = try await provider.fetchPlayableURL(songID: "b", quality: .lossless)
        let otherQuality = try await provider.fetchPlayableURL(songID: "a", quality: .exhigh)
        let fresh = try await provider.fetchPlayableURL(songID: "a", quality: .lossless, forceRefresh: true)
        XCTAssertNotEqual(old.url, fresh.url)
        let cachedOther = try await provider.fetchPlayableURL(songID: "b", quality: .lossless)
        let cachedOtherQuality = try await provider.fetchPlayableURL(songID: "a", quality: .exhigh)
        let cachedFresh = try await provider.fetchPlayableURL(songID: "a", quality: .lossless)
        XCTAssertEqual(cachedOther.url, other.url)
        XCTAssertEqual(cachedOtherQuality.url, otherQuality.url)
        XCTAssertEqual(cachedFresh.url, fresh.url)
        let count = await stub.totalRequests
        let probes = await stub.probes
        XCTAssertEqual(count, 4)
        XCTAssertEqual(probes, [old.url, other.url, otherQuality.url, fresh.url])
    }

    func testErrorsStayDistinctAndTimeoutDoesNotPoisonURLCache() async throws {
        let stub = PlaybackEndpointStub()
        let provider = makeProvider(stub)
        for (id, expected) in [("timeout", MusicError.requestTimeout), ("cancelled", .cancelled),
                               ("denied", .playbackAccessDenied), ("rate", .rateLimited)] {
            do {
                _ = try await provider.fetchPlayableURL(songID: id, quality: .exhigh)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(MusicError.from(error), expected)
            }
        }
        for (id, status) in [("auth", 403), ("server", 503)] {
            do {
                _ = try await provider.fetchPlayableURL(songID: id, quality: .exhigh)
                XCTFail("Expected HTTP \(status)")
            } catch {
                guard case .apiError(let code, _) = MusicError.from(error) else {
                    return XCTFail("Unexpected \(error)")
                }
                XCTAssertEqual(code, status)
            }
        }
        let recovered = try await provider.fetchPlayableURL(songID: "timeout", quality: .exhigh)
        XCTAssertEqual(recovered.url.lastPathComponent, "2")
        let probes = await stub.probes
        XCTAssertEqual(probes.count, 1)
    }

    func testResponseTypeIsOnlyACodecHintAndURLIsNotEvidence() async throws {
        let provider = makeProvider(PlaybackEndpointStub())
        let mp3 = try await provider.fetchPlayableURL(songID: "mp3", quality: .lossless)
        let wrong = try await provider.fetchPlayableURL(songID: "wrong", quality: .lossless)
        XCTAssertEqual(mp3.quality.codec, "MP3")
        XCTAssertNil(wrong.quality.codec)
        XCTAssertNil(NeteaseProvider.codecName("unknown-container"))
        XCTAssertNil(NeteaseProvider.codecName("m4a"))
    }
    func testCDNForbiddenIsExpiredSourceAndRefreshReprobes() async throws {
        let provider = makeProvider(PlaybackEndpointStub())
        do {
            _ = try await provider.fetchPlayableURL(songID: "expired", quality: .exhigh)
            XCTFail("Expected the CDN to reject the expired address")
        } catch {
            XCTAssertEqual(MusicError.from(error), .streamURLInvalid)
        }
        let fresh = try await provider.fetchPlayableURL(songID: "expired", quality: .exhigh, forceRefresh: true)
        XCTAssertEqual(fresh.url.lastPathComponent, "2")
    }

    func testAccountAndOlderInFlightResponsesRemainIsolated() async throws {
        let stub = PlaybackEndpointStub()
        let account = StubAccount()
        let provider = makeProvider(stub, cookie: { account.cookie })
        let a = try await provider.fetchPlayableURL(songID: "same", quality: .lossless)
        account.update("test-b")
        let b = try await provider.fetchPlayableURL(songID: "same", quality: .lossless)
        XCTAssertNotEqual(a.url, b.url)
        _ = try await provider.fetchPlayableURL(songID: "same", quality: .lossless, forceRefresh: true)
        account.update("test-a")
        let original = try await provider.fetchPlayableURL(songID: "same", quality: .lossless)
        XCTAssertEqual(original.url, a.url)

        let gate = ManualGate()
        defer { gate.open() }
        let firstStarted = expectation(description: "first request in flight")
        await stub.holdFirstRequest(on: gate, started: firstStarted)
        let old = Task { try await provider.fetchPlayableURL(songID: "holding", quality: .lossless) }
        await fulfillment(of: [firstStarted], timeout: 2)
        let fresh = try await provider.fetchPlayableURL(songID: "holding", quality: .lossless, forceRefresh: true)
        gate.open()
        let stale = try await old.value
        XCTAssertNotEqual(stale.url, fresh.url)
        let hit = try await provider.fetchPlayableURL(songID: "holding", quality: .lossless)
        XCTAssertEqual(hit.url, fresh.url)
        let requests = await stub.totalRequests
        XCTAssertEqual(requests, 5)
    }

}


private final class StubAccount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "test-a"
    var cookie: String { lock.withLock { value } }
    func update(_ cookie: String) { lock.withLock { value = cookie } }
}
