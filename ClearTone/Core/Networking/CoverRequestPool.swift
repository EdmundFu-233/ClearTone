import Foundation

/// 封面和头像共用并发预算。同图多个视图共享下载，最后一个视图离开就取消。
@MainActor
final class CoverRequestPool<Image: Sendable> {
    private final class Request {
        let load: @MainActor () async -> Image?
        var waiters: [UUID: CheckedContinuation<Image?, Never>] = [:]
        var task: Task<Void, Never>?

        init(load: @escaping @MainActor () async -> Image?) { self.load = load }
    }

    private let limit: Int
    private var running = 0
    private var requests: [String: Request] = [:]
    private var waiting: [String] = []

    init(limit: Int = 6) {
        precondition(limit > 0)
        self.limit = limit
    }

    func image(for key: String, load: @escaping @MainActor () async -> Image?) async -> Image? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let request = requests[key] {
                    request.waiters[id] = continuation
                } else {
                    let request = Request(load: load)
                    request.waiters[id] = continuation
                    requests[key] = request
                    waiting.append(key)
                    pump()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key: key, id: id) }
        }
    }

    private func cancel(key: String, id: UUID) {
        guard let request = requests[key], let waiter = request.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: nil)
        guard request.waiters.isEmpty else { return }
        requests[key] = nil
        if let task = request.task {
            // 等底层下载/解码真正退出才归还名额。
            task.cancel()
        } else {
            waiting.removeAll { $0 == key }
        }
    }

    private func pump() {
        while running < limit, !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let request = requests[key] else { continue }
            running += 1
            request.task = Task {
                let result = Task.isCancelled ? nil : await request.load()
                running -= 1
                // 取消后立刻滚回同一张图时，旧请求不能移除新请求。
                if requests[key] === request {
                    requests[key] = nil
                    for waiter in request.waiters.values { waiter.resume(returning: result) }
                    request.waiters.removeAll()
                }
                pump()
            }
        }
    }
}
