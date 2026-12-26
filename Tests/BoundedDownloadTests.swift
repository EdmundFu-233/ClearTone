import XCTest
@testable import ClearTone

private final class ChunkedFixtureState: @unchecked Sendable {
    struct Configuration {
        var chunkCount = 8
        var chunkSize = 1024
        var delay: TimeInterval = 0
        var declaredLength: Int?
        var statusCode = 200
    }
    let lock = NSLock()
    var configuration = Configuration()
    var sentBytes = 0
    var stopped = false
}

private final class ChunkedFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let state = ChunkedFixtureState()
    private let instanceLock = NSLock()
    private var instanceStopped = false

    static func configure(_ configuration: ChunkedFixtureState.Configuration) {
        state.lock.lock()
        state.configuration = configuration
        state.sentBytes = 0
        state.stopped = false
        state.lock.unlock()
    }

    static var sentBytes: Int {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.sentBytes
    }

    static var stopped: Bool {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.stopped
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.state.lock.lock()
        let configuration = Self.state.configuration
        Self.state.lock.unlock()
        var headers: [String: String] = [:]
        if let declaredLength = configuration.declaredLength {
            headers["Content-Length"] = String(declaredLength)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: configuration.statusCode, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        DispatchQueue.global().async { [self] in
            for _ in 0..<configuration.chunkCount {
                instanceLock.lock()
                let cancelled = instanceStopped
                instanceLock.unlock()
                if cancelled { return }
                let chunk = Data(repeating: 7, count: configuration.chunkSize)
                Self.state.lock.lock()
                Self.state.sentBytes += chunk.count
                Self.state.lock.unlock()
                client?.urlProtocol(self, didLoad: chunk)
                if configuration.delay > 0 { Thread.sleep(forTimeInterval: configuration.delay) }
            }
            instanceLock.lock()
            let cancelled = instanceStopped
            instanceLock.unlock()
            if !cancelled { client?.urlProtocolDidFinishLoading(self) }
        }
    }

    override func stopLoading() {
        instanceLock.lock()
        instanceStopped = true
        instanceLock.unlock()
        Self.state.lock.lock()
        Self.state.stopped = true
        Self.state.lock.unlock()
    }
}

final class BoundedDownloadTests: XCTestCase {
    private let url = URL(string: "https://fixture.invalid/chunked")!

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedFixtureProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testUnknownLengthStopsAtLimitPlusOneWithoutBufferingWholeBody() async throws {
        let limit = 32 * 1024
        ChunkedFixtureProtocol.configure(.init(chunkCount: 64, chunkSize: 4096, delay: 0.001, declaredLength: nil))
        do {
            _ = try await BoundedDownload.data(session: session(), from: url, limit: limit)
            XCTFail("超限响应必须失败")
        } catch BoundedDownloadError.tooLarge(let actualLimit, let received) {
            XCTAssertEqual(actualLimit, limit)
            XCTAssertEqual(received, limit + 1, "接收过程本身应在第一个超限字节终止")
        }
        let stopped = await waitUntil { ChunkedFixtureProtocol.stopped }
        XCTAssertTrue(stopped)
    }

    func testDeclaredOversizeIsRejectedBeforeBodyConsumption() async {
        let limit = 1024
        ChunkedFixtureProtocol.configure(.init(chunkCount: 8, chunkSize: 1024, declaredLength: 8192))
        do {
            _ = try await BoundedDownload.data(session: session(), from: url, limit: limit)
            XCTFail("声明大小超限必须失败")
        } catch BoundedDownloadError.tooLarge(_, let received) {
            XCTAssertEqual(received, 0)
        } catch {
            XCTFail("错误类型不符合预期: \(error)")
        }
    }

    func testSmallChunkedResponseStillReturnsExactBytes() async throws {
        ChunkedFixtureProtocol.configure(.init(chunkCount: 3, chunkSize: 100, declaredLength: nil))
        let data = try await BoundedDownload.data(session: session(), from: url, limit: 300)
        XCTAssertEqual(data, Data(repeating: 7, count: 300))
    }

    func testErrorStatusDoesNotReturnResponseBody() async {
        ChunkedFixtureProtocol.configure(.init(statusCode: 404))
        do {
            _ = try await BoundedDownload.data(session: session(), from: url, limit: 8192)
            XCTFail("HTTP 错误页不能当成图片")
        } catch {
            XCTAssertEqual(error as? BoundedDownloadError, .invalidResponse)
        }
    }

    func testOversizedSingleChunkRejectedBeforeAppending() async {
        ChunkedFixtureProtocol.configure(.init(chunkCount: 1, chunkSize: 256 * 1024))
        do {
            _ = try await BoundedDownload.data(session: session(), from: url, limit: 1024)
            XCTFail("单个数据块也必须检查大小")
        } catch {
            XCTAssertEqual(error as? BoundedDownloadError, .tooLarge(limit: 1024, receivedBytes: 1025))
        }
    }

    func testCancellationStopsStreaming() async throws {
        ChunkedFixtureProtocol.configure(.init(chunkCount: 1000, chunkSize: 1024, delay: 0.01, declaredLength: nil))
        let session = session()
        let url = url
        let task = Task {
            try await BoundedDownload.data(session: session, from: url, limit: 2 * 1024 * 1024)
        }
        let started = await waitUntil { ChunkedFixtureProtocol.sentBytes > 0 }
        XCTAssertTrue(started)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("已取消的下载不能返回部分内容")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let stopped = await waitUntil { ChunkedFixtureProtocol.stopped }
        XCTAssertTrue(stopped, "快速滚动取消必须传播到底层下载")
    }
}
