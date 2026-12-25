import CryptoKit
import Foundation

/// 管理内置的 Node.js 辅助进程，运行 NeteaseCloudMusicApiEnhanced
/// 安全约束：仅监听 127.0.0.1，每次启动生成随机端口与访问 token，随主应用退出
@MainActor
public final class HelperProcessManager: ObservableObject {
    public static let shared = HelperProcessManager()

    @Published public private(set) var state: State = .stopped
    @Published public private(set) var lastError: String?

    public enum State: Equatable {
        case stopped
        case starting
        case running(port: Int)
        case failed(String)
    }

    private var process: Process?
    private var port: Int = 0
    private var authToken: String = ""
    private var healthCheckTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    /// 进行中的启动任务：并发调用 start() 时等待同一次启动，避免返回时进程尚未就绪
    private var startupTask: Task<Void, Error>?

    /// 辅助进程运行目录（包含 node 二进制与 API 代码）
    private var runtimeDirectory: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/HelperRuntime")
    }

    /// 开发模式下使用源码目录
    private var devRuntimeDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core/Networking
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // ClearTone
            .appendingPathComponent("Resources/HelperRuntime")
    }

    private init() {}

    // MARK: - Public API

    /// 启动辅助进程；已在启动中则等待同一次启动完成后再返回
    public func start() async throws {
        if let startupTask {
            try await startupTask.value
            return
        }
        guard state == .stopped || state.isFailed else { return }
        let task = Task { try await self.performStart() }
        startupTask = task
        defer { startupTask = nil }
        try await task.value
    }

    private func performStart() async throws {
        state = .starting
        lastError = nil

        // 1. 定位 runtime
        let runtimeDir = resolveRuntimeDirectory()
        guard FileManager.default.fileExists(atPath: runtimeDir.path) else {
            let msg = "辅助进程运行时未找到: \(runtimeDir.path)。请先运行 scripts/setup-helper.sh"
            state = .failed(msg)
            lastError = msg
            throw MusicError.helperProcessUnavailable
        }

        let nodeBinary = runtimeDir.appendingPathComponent("bin/node")
        let apiScript = runtimeDir.appendingPathComponent("api/app.js")
        guard FileManager.default.fileExists(atPath: nodeBinary.path),
              FileManager.default.fileExists(atPath: apiScript.path) else {
            let msg = "辅助进程文件不完整（缺少 node 或 app.js）"
            state = .failed(msg)
            lastError = msg
            throw MusicError.helperProcessUnavailable
        }

        // 2-4. 端口被抢占时进程会立刻退出，换个端口再来，不必让用户手动重试
        for attempt in 1...Self.maxLaunchAttempts {
            do {
                try await launch(nodeBinary: nodeBinary, apiScript: apiScript, runtimeDir: runtimeDir)
                return
            } catch LaunchFailure.exitedEarly where attempt < Self.maxLaunchAttempts {
                CTLog.helper.warning("辅助进程启动后立即退出，换端口重试（第 \(attempt) 次）")
                state = .starting
            } catch LaunchFailure.exitedEarly {
                let msg = "本地服务启动后立即退出，请查看 helper.log"
                state = .failed(msg)
                lastError = msg
                throw MusicError.helperProcessUnavailable
            }
        }
    }

    private static let maxLaunchAttempts = 3

    private enum LaunchFailure: Error {
        /// 进程在就绪之前就退出了（端口冲突、脚本加载失败）
        case exitedEarly
    }

    private func launch(nodeBinary: URL, apiScript: URL, runtimeDir: URL) async throws {
        // 2. 随机端口与 token
        guard let freePort = Self.pickAvailablePort() else {
            state = .failed("没有可用的本地端口")
            lastError = "没有可用的本地端口"
            throw MusicError.helperProcessUnavailable
        }
        port = freePort
        authToken = UUID().uuidString

        // 3. 启动进程
        let proc = Process()
        proc.executableURL = nodeBinary
        proc.arguments = [apiScript.path]
        // 以 api 目录为工作目录，保证 dotenv/.env 与相对路径配置解析正确
        proc.currentDirectoryURL = runtimeDir.appendingPathComponent("api")

        proc.environment = Self.makeHelperEnvironment(
            from: ProcessInfo.processInfo.environment,
            port: port,
            authToken: authToken
        )

        let logDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/ClearTone")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("helper.log")
        let logHandle = Self.makeLogHandle(at: logURL)
        proc.standardOutput = logHandle
        proc.standardError = logHandle

        proc.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self = self else { return }
                // 启动阶段的退出由 `waitForHealthy` 发现并处理，这里只管运行中的意外退出
                if self.process == process, case .running = self.state {
                    CTLog.helper.warning("辅助进程意外退出，code: \(process.terminationStatus)")
                    self.state = .failed("辅助进程意外退出 (code \(process.terminationStatus))")
                    self.cleanup()
                    // 自动重启（存入 restartTask，stop() 时可取消）
                    self.restartTask?.cancel()
                    self.restartTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, !Task.isCancelled else { return }
                        self.restartTask = nil
                        try? await self.start()
                    }
                }
            }
        }

        do {
            try proc.run()
            self.process = proc

            // 将子进程加入与主进程相同的进程组，确保主应用退出时子进程被杀死
            // 使用 setsid 的反向操作：不调用 setsid，让子进程属于主进程组
        } catch {
            state = .failed("启动失败: \(error.ctUserMessage)")
            lastError = error.ctUserMessage
            throw MusicError.helperProcessUnavailable
        }

        // 4. 等待健康检查通过。Node 在监听前会刷新匿名 token 与 xeapi 公钥，
        // 弱网下三次重试可能明显超过旧 15 秒；这里区分“进程已起但远端初始化
        // 尚未完成”的超时，业务请求仍得到可重试的 helperProcessTimeout。
        do {
            try await waitForHealthy(proc, timeout: 45)
            state = .running(port: port)
            CTLog.helper.info("辅助进程启动成功，端口 \(self.port)")
            startHealthMonitoring()
        } catch let failure as LaunchFailure {
            stopProcess()
            throw failure
        } catch {
            stop()
            state = .failed("本地服务初始化超时")
            lastError = "本地服务仍在初始化（匿名凭据/加密公钥），请稍后重试"
            throw MusicError.helperProcessTimeout
        }
    }

    public func stop() {
        healthCheckTask?.cancel()
        healthCheckTask = nil
        restartTask?.cancel()
        restartTask = nil
        stopProcess()
    }

    public func restart() async throws {
        // 健康监控任务自触发重启时不能先取消自身：
        // 否则下方 Task.sleep 会抛出取消异常被 try? 吞掉，start() 永远不执行，服务卡在 stopped
        stopProcess()
        try await Task.sleep(for: .milliseconds(500))
        try await start()
    }

    /// 终止进程并清理状态（不触碰健康监控任务，供 restart 复用）
    private func stopProcess() {
        if let proc = process, proc.isRunning {
            proc.terminate()
            // 给 2 秒优雅退出，然后强杀
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL) }
            }
        }
        cleanup()
        state = .stopped
        CTLog.helper.info("辅助进程已停止")
    }

    /// 辅助进程的环境变量白名单。
    ///
    /// 不能继承调用者的整份环境：`NODE_OPTIONS` 可以让 Node 在启动时
    /// `--require` 任意脚本，`NODE_TLS_REJECT_UNAUTHORIZED=0` 能关掉 TLS
    /// 校验，`DYLD_INSERT_LIBRARIES` / `LD_PRELOAD` 则直接注入动态库。
    /// 这些变量一旦从父进程（例如从终端启动 App，或恶意 launcher）带进来，
    /// 辅助进程就不再是「只能访问网易云的受控网络客户端」。
    nonisolated static func makeHelperEnvironment(
        from base: [String: String],
        port: Int,
        authToken: String
    ) -> [String: String] {
        let allowed = [
            "HOME", "TMPDIR", "PATH", "USER", "LOGNAME", "SHELL",
            "LANG", "LC_ALL", "LC_CTYPE", "TZ",
        ]
        var env = base.filter { allowed.contains($0.key) }
        env["PORT"] = String(port)
        env["CT_AUTH_TOKEN"] = authToken
        env["HOST"] = "127.0.0.1"
        env["NODE_ENV"] = "production"
        // 清除代理环境变量，避免 request 库走用户/系统代理
        env["http_proxy"] = ""; env["https_proxy"] = ""
        env["HTTP_PROXY"] = ""; env["HTTPS_PROXY"] = ""
        env["no_proxy"] = ""; env["NO_PROXY"] = ""
        return env
    }

    /// 查询串的百分号编码。
    ///
    /// `URLComponents.queryItems` **不会**编码 `+`（它属于 `urlQueryAllowed`），
    /// 而辅助进程是 Express 5，默认用 Node 的 `querystring` 解析查询串，会把
    /// 字面 `+` 解码成空格 —— macOS 搜「C++」到上游变成「C  」。
    /// 这里显式把 `+`（以及 `&`/`=`）从允许集里去掉，保证它们被转义。
    /// 顺带按 key 排序，让同一组参数的 URL 稳定可测。
    nonisolated static func percentEncodedQuery(_ query: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        }
        return query
            .sorted { $0.key < $1.key }
            .map { "\(encode($0.key))=\(encode($0.value))" }
            .joined(separator: "&")
    }

    /// 构造带鉴权的请求 URL
    public func makeURL(path: String, query: [String: String] = [:]) throws -> URL {
        guard case .running(let port) = state else { throw MusicError.helperProcessUnavailable }
        var components = URLComponents(string: "http://127.0.0.1:\(port)\(path)")
        // 不能走 `components.queryItems`：见 `percentEncodedQuery` 的说明
        if !query.isEmpty {
            components?.percentEncodedQuery = Self.percentEncodedQuery(query)
        }
        guard let url = components?.url else { throw MusicError.invalidResponse }
        return url
    }

    public func applyAuth(to request: inout URLRequest) {
        request.setValue(authToken, forHTTPHeaderField: "X-CT-Token")
    }

    // MARK: - Private

    private func resolveRuntimeDirectory() -> URL {
        let bundled = runtimeDirectory
        if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        return devRuntimeDirectory
    }

    private func waitForHealthy(_ proc: Process, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            guard proc.isRunning else { throw LaunchFailure.exitedEarly }
            if let healthy = try? await performHealthCheck(), healthy { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw MusicError.helperProcessTimeout
    }

    private func performHealthCheck() async throws -> Bool {
        guard case .running = state, port > 0 else {
            // starting 阶段也允许检查
            guard port > 0 else { return false }
            return try await checkPort(port)
        }
        return try await checkPort(port)
    }

    private func checkPort(_ port: Int) async throws -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/ct_health")!)
        // 只认「200」不够：端口可能被别的本机进程占着，随后 token 和登录 Cookie 就会
        // 发给它。所以让对方证明自己知道 token，而探测请求里不带 token 本身。
        let nonce = UUID().uuidString
        request.setValue(nonce, forHTTPHeaderField: "X-CT-Nonce")
        request.timeoutInterval = 2
        let (data, response) = try await Self.healthSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return Self.isValidHealthProof(data, nonce: nonce, token: authToken)
    }

    nonisolated static func isValidHealthProof(_ data: Data, nonce: String, token: String) -> Bool {
        guard !token.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proof = json["proof"] as? String else { return false }
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data(nonce.utf8), using: SymmetricKey(data: Data(token.utf8))
        ).map { String(format: "%02x", $0) }.joined()
        return proof == expected
    }

    /// 在 21000–29000 里挑一个当前能绑定的端口。
    nonisolated static func pickAvailablePort(attempts: Int = 50) -> Int? {
        for _ in 0..<attempts {
            let candidate = Int.random(in: 21000...29000)
            if canBind(port: candidate) { return candidate }
        }
        return nil
    }

    nonisolated static func canBind(port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// 健康检查不跟随重定向：答复必须来自这个端口本身。
    private static let healthSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 4
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(
            configuration: config,
            delegate: RedirectGuard(),
            delegateQueue: nil
        )
    }()

    private func startHealthMonitoring() {
        healthCheckTask?.cancel()
        healthCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self = self, !Task.isCancelled else { return }
                // 检查进程是否仍在运行
                let processAlive = self.process?.isRunning ?? false
                let healthy = (try? await self.performHealthCheck()) ?? false
                if !processAlive || !healthy {
                    CTLog.helper.warning("辅助进程异常 (alive=\(processAlive), healthy=\(healthy))，尝试重启")
                    self.state = .failed("辅助进程异常退出")
                    self.restartFromMonitor()
                    return
                }
            }
        }
    }

    /// 健康监控触发的重启：把“取消监控任务”与“重启动作”分离，
    /// 重启在新的未被取消的任务中执行；失败时重新挂起监控继续自动恢复
    private func restartFromMonitor() {
        healthCheckTask?.cancel()
        healthCheckTask = nil
        stopProcess()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self = self, !Task.isCancelled else { return }
            self.restartTask = nil
            do {
                try await self.start()
            } catch {
                CTLog.helper.error("健康检查自动重启失败: \(error.localizedDescription)")
                self.state = .failed("辅助进程异常退出")
                self.startHealthMonitoring()
            }
        }
    }

    private func cleanup() {
        process = nil
        port = 0
        authToken = ""
    }

    /// 打开辅助进程日志（追加写），必要时先创建文件。
    ///
    /// ## 这里曾经有一个静默失效的 bug
    ///
    /// `FileHandle(forWritingTo:)` **不会创建文件** —— 文件不存在时抛错。
    /// 原实现是 `(try? FileHandle(forWritingTo: logURL)) ?? FileHandle.nullDevice`：
    /// 错误被 `try?` 吞掉，于是句柄回落到 `/dev/null`，
    /// **辅助进程的日志一条都不会落盘，而且没有任何报错**。
    /// 只有当 `helper.log` 碰巧已经存在时才工作 ——
    /// 于是「先手工建过文件」的机器上看日志正常，新机器上日志永远空白，
    /// 而日志恰恰是排查辅助进程问题的唯一手段。
    ///
    /// 现在显式建文件并 seek 到末尾，保证多次启动之间是追加关系。
    nonisolated static func makeLogHandle(at url: URL, maxBytes: Int = 5 * 1024 * 1024) -> FileHandle {
        let fm = FileManager.default
        // 轮转：Node 对每个请求都打 INFO（含 ANSI 色码），崩溃重启循环还会不断
        // 重开句柄，无人清理时可涨到百 MB 级。
        rotateLogIfNeeded(at: url, maxBytes: maxBytes)

        if !fm.fileExists(atPath: url.path) {
            // createFile 返回 false 表示已存在或失败；两种情况都继续往下走，
            // 下面的 open 才是真正的判断
            fm.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        // 旧版本按默认 umask 建出来的是 0644；Node 每个请求都写 INFO，
        // 日志里可能带接口路径与查询参数，只应当前用户可读。
        try? fm.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        guard let handle = try? FileHandle(forWritingTo: url) else {
            // 兜底：open 的语义就是「不存在则创建」，与 forWritingTo 不同
            if let handle = FileHandle(forWritingAtPath: url.path) { return handle }
            return FileHandle.nullDevice
        }
        _ = try? handle.seekToEnd()
        return handle
    }

    /// 超过阈值就把 helper.log 轮转为 helper.log.1，保留最近两份。
    /// 崩溃重启循环会不断重开句柄，没有轮转时文件会单调增长。
    nonisolated private static func rotateLogIfNeeded(at url: URL, maxBytes: Int = 5 * 1024 * 1024) {
        let fm = FileManager.default
        let rotated = url.appendingPathExtension("1")
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > maxBytes else { return }
        try? fm.removeItem(at: rotated)
        try? fm.moveItem(at: url, to: rotated)
        try? fm.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: rotated.path
        )
    }
}

extension HelperProcessManager.State {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}


