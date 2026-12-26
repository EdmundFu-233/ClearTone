import XCTest

@MainActor
final class CoverRequestPoolTests: XCTestCase {
    func testSharedRequestSurvivesOneCancellation() async {
        let pool = CoverRequestPool<Int>(limit: 1)
        let started = ManualGate()
        let finish = ManualGate()
        let first = Task {
            await pool.image(for: "a") {
                started.open()
                await finish.wait()
                return Task.isCancelled ? nil : 1
            }
        }
        await started.wait()
        let joined = ManualGate()
        let second = Task {
            joined.open()
            return await pool.image(for: "a") { 2 }
        }
        await joined.wait()
        first.cancel()
        let abandoned = await first.value
        XCTAssertNil(abandoned)
        finish.open()
        let shared = await second.value
        XCTAssertEqual(shared, 1)
    }

    func testQueuedCancellationNeverLoadsAndRunningSlotWaitsForExit() async {
        let pool = CoverRequestPool<Int>(limit: 1)
        let started = ManualGate()
        let finish = ManualGate()
        let running = Task {
            await pool.image(for: "a") {
                started.open()
                await finish.wait()
                XCTAssertTrue(Task.isCancelled)
                return 1
            }
        }
        await started.wait()
        let enqueued = ManualGate()
        let queued = Task {
            enqueued.open()
            return await pool.image(for: "b") { XCTFail("已离屏的封面不应启动"); return 2 }
        }
        await enqueued.wait()
        queued.cancel()
        _ = await queued.value
        running.cancel()
        _ = await running.value
        let replacement = Task { await pool.image(for: "a") { 3 } }
        finish.open()
        let value = await replacement.value
        XCTAssertEqual(value, 3)
    }
}
