import Foundation

enum BoundedDownloadError: Error, Equatable {
    case invalidResponse
    /// 声明长度超限时为 0，流式超限时为第一个越界字节的位置。
    case tooLarge(limit: Int, receivedBytes: Int)
}

/// 复用封面加载器的连接池、磁盘缓存和超时策略。按 URLSession 交付的数据块处理，
/// 避免 AsyncBytes 的逐字节迭代和额外的中转数组。
enum BoundedDownload {
    static func data(session: URLSession, from url: URL, limit: Int) async throws -> Data {
        precondition(limit > 0)
        let receiver = Receiver(limit: limit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(session: session, url: url, continuation: continuation)
            }
        } onCancel: {
            receiver.cancel()
        }
    }

    /// 每个请求独立持有接收缓冲。锁同时保护取消与启动的竞态、回调和唯一的完成出口。
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var continuation: CheckedContinuation<Data, Error>?
        private var cancelled = false
        private var buffer = Data()
        private var failure: BoundedDownloadError?

        init(limit: Int) { self.limit = limit }

        func start(session: URLSession, url: URL, continuation: CheckedContinuation<Data, Error>) {
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            let task = session.dataTask(with: url)
            task.delegate = self
            self.task = task
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func cancel() {
            let current = lock.withLock {
                cancelled = true
                return task
            }
            current?.cancel()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let disposition: URLSession.ResponseDisposition = lock.withLock {
                guard !cancelled else { return .cancel }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    failure = .invalidResponse
                    return .cancel
                }
                guard http.expectedContentLength <= limit else {
                    failure = .tooLarge(limit: limit, receivedBytes: 0)
                    return .cancel
                }
                // 不为仅声明了大长度、还没收到正文的响应立即分配整块内存。
                if http.expectedContentLength > 0 {
                    buffer.reserveCapacity(min(256 * 1024, Int(http.expectedContentLength)))
                }
                return .allow
            }
            completionHandler(disposition)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let overflow = lock.withLock {
                guard !cancelled, failure == nil else { return false }
                guard data.count <= limit - buffer.count else {
                    failure = .tooLarge(limit: limit, receivedBytes: limit + 1)
                    buffer = Data()
                    return true
                }
                buffer.append(data)
                return false
            }
            if overflow { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let completion = continuation
            continuation = nil
            self.task = nil
            let result: Result<Data, Error>
            if cancelled { result = .failure(CancellationError()) }
            else if let failure { result = .failure(failure) }
            else if let error { result = .failure(error) }
            else { result = .success(buffer) }
            buffer = Data()
            lock.unlock()
            completion?.resume(with: result)
        }
    }
}
