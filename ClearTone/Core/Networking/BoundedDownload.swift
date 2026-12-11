import Foundation

enum BoundedDownloadError: Error, Equatable {
    case invalidResponse
    /// `receivedBytes` 是交给接收循环的字节数；拒绝时最多为 limit + 1。
    case tooLarge(limit: Int, receivedBytes: Int)
}

/// 在响应体接收过程中执行体积上限，避免 URLSession.data 先分配完整大文件。
enum BoundedDownload {
    static func data(session: URLSession, from url: URL, limit: Int) async throws -> Data {
        precondition(limit > 0)
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw BoundedDownloadError.invalidResponse
        }
        if http.expectedContentLength > limit {
            throw BoundedDownloadError.tooLarge(limit: limit, receivedBytes: 0)
        }

        var data = Data()
        data.reserveCapacity(min(limit, max(0, Int(http.expectedContentLength))))
        var chunk: [UInt8] = []
        chunk.reserveCapacity(64 * 1024)
        var received = 0

        func flushChunk() {
            data.append(contentsOf: chunk)
            chunk.removeAll(keepingCapacity: true)
        }

        do {
            for try await byte in bytes {
                try Task.checkCancellation()
                received += 1
                guard received <= limit else {
                    throw BoundedDownloadError.tooLarge(limit: limit, receivedBytes: received)
                }
                chunk.append(byte)
                if chunk.count == 64 * 1024 { flushChunk() }
            }
        } catch {
            // 结束 AsyncBytes 迭代会取消底层 URLSession 任务；不要继续收镜像或分块。
            throw error
        }
        flushChunk()
        return data
    }
}
