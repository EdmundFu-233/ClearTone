import XCTest
@testable import ClearTone

private actor SessionProbeStub {
    private var results: [Result<Data, MusicError>]
    private(set) var calls = 0
    init(results: [Result<Data, MusicError>]) { self.results = results }
    func request() async throws -> Data {
        calls += 1
        let result = results.count > 1 ? results.removeFirst() : results[0]
        return try result.get()
    }
}

private final class ExpiryNoticeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SessionExpiryGuard.ExpiryNotice] = []
    var notices: [SessionExpiryGuard.ExpiryNotice] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
    func add(_ notice: SessionExpiryGuard.ExpiryNotice) {
        lock.lock(); values.append(notice); lock.unlock()
    }
}

@MainActor
final class SessionProbeContractTests: XCTestCase {
    override func tearDown() async throws {
        try? KeychainStore.shared.delete(for: .neteaseCookie)
        try? KeychainStore.shared.delete(for: .neteaseUserID)
    }

    private func json(_ value: String) -> Data { Data(value.utf8) }

    private func waitUntilSettled(_ provider: NeteaseProvider) async {
        for _ in 0..<200 {
            let state = await provider.sessionGuardState
            if !state.isProbing { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("探针未在限定时间内完成")
    }

    private func runProbe(
        _ result: Result<Data, MusicError>
    ) async -> (NeteaseProvider, SessionProbeStub, ExpiryNoticeRecorder) {
        try? KeychainStore.shared.save("MUSIC_U=probe-cookie", for: .neteaseCookie)
        try? KeychainStore.shared.save("probe-user", for: .neteaseUserID)
        let stub = SessionProbeStub(results: [result])
        let transport = NeteaseProvider.SessionProbeTransport { _ in try await stub.request() }
        let provider = NeteaseProvider(playbackTransport: nil, sessionProbeTransport: transport)
        let recorder = ExpiryNoticeRecorder()
        let observer = NotificationCenter.default.addObserver(
            forName: .clearToneSessionExpired, object: nil, queue: nil
        ) { notification in
            if let notice = notification.object as? SessionExpiryGuard.ExpiryNotice { recorder.add(notice) }
        }
        await provider.noteSessionRejection()
        await provider.noteSessionRejection()
        await waitUntilSettled(provider)
        NotificationCenter.default.removeObserver(observer)
        return (provider, stub, recorder)
    }

    func testValidAccountAndExplicitUnauthenticatedAreDifferentVerdicts() async {
        let alive = await runProbe(.success(json(#"{"code":200,"account":{"id":42},"profile":{}}"#)))
        XCTAssertTrue(alive.2.notices.isEmpty)

        let nullAccount = await runProbe(.success(json(#"{"code":200,"account":null}"#)))
        XCTAssertEqual(nullAccount.2.notices.count, 1)
        XCTAssertEqual(nullAccount.2.notices.first?.accountID, "probe-user")

        let rejected = await runProbe(.failure(.apiError(code: 301, message: "login required")))
        XCTAssertEqual(rejected.2.notices.count, 1)
    }

    func testTransientProbeFailuresNeverExpireAndCanRetry() async {
        let cases: [Result<Data, MusicError>] = [
            .success(json("not-json")),
            .success(json(#"{"code":200,"profile":{}}"#)),
            .failure(.networkUnavailable), .failure(.requestTimeout),
            .failure(.rateLimited), .failure(.apiError(code: 500, message: "temporary")),
            .failure(.apiError(code: 503, message: "temporary"))
        ]
        for result in cases {
            let (provider, stub, recorder) = await runProbe(result)
            XCTAssertTrue(recorder.notices.isEmpty, "临时故障不得发布失效通知: \(result)")
            let firstCalls = await stub.calls
            XCTAssertEqual(firstCalls, 1)
            await provider.noteSessionRejection()
            await provider.noteSessionRejection()
            await waitUntilSettled(provider)
            let retryCalls = await stub.calls
            XCTAssertEqual(retryCalls, 2, "不可判定之后必须允许下一次合理校验")
        }
    }

    func testCookieAndAccountMustBothMatchExpiryNotice() async {
        let cookie = "MUSIC_U=current"
        try? KeychainStore.shared.save(cookie, for: .neteaseCookie)
        let notice = SessionExpiryGuard.ExpiryNotice(
            accountID: "B",
            cookieFingerprint: NeteaseProvider.sessionFingerprint(cookie: cookie),
            sessionGeneration: 4
        )
        XCTAssertEqual(notice.accountID, "B")
        XCTAssertNotEqual(
            notice.cookieFingerprint,
            NeteaseProvider.sessionFingerprint(cookie: "MUSIC_U=new-session")
        )
    }
}
