import Foundation

/// 「网易云会话真的失效了」的定罪闸门。单次 301/403 只记疑似，
/// 连续达到阈值后用 `/user/account` 旁证；临时故障不能当成过期证据。
public struct SessionExpiryGuard: Sendable, Equatable {
    public enum Decision: Equatable, Sendable {
        case ignore
        case probeSession
        case sessionAlive
        case sessionExpired
        /// 网络、限流、本地服务或响应格式暂时无法证明会话状态。
        case sessionIndeterminate
    }

    public enum ProbeVerdict: Equatable, Sendable {
        case alive
        case unauthenticated
        case indeterminate
    }

    public struct ProbeTicket: Equatable, Sendable {
        public let sessionGeneration: Int
        public let probeID: Int
    }

    /// 通知只携带身份标识，不携带 Cookie 原文。AppState 投递时还要与
    /// 当前账号和当前 Cookie 指纹同时匹配，避免 A 的排队通知退出 B。
    public struct ExpiryNotice: Sendable {
        public let accountID: String
        public let cookieFingerprint: String
        public let sessionGeneration: Int

        public init(accountID: String, cookieFingerprint: String, sessionGeneration: Int) {
            self.accountID = accountID
            self.cookieFingerprint = cookieFingerprint
            self.sessionGeneration = sessionGeneration
        }
    }

    public static let suspicionThreshold = 2

    public private(set) var suspicionCount = 0
    public private(set) var isProbing = false
    public private(set) var sessionGeneration = 0
    public private(set) var activeProbe: ProbeTicket?
    private var nextProbeID = 0

    public init() {}

    /// 记录一次 301/403。需要探针时可读取 `activeProbe` 取得本次票据。
    public mutating func noteRejection() -> Decision {
        suspicionCount += 1
        guard suspicionCount >= Self.suspicionThreshold, !isProbing else { return .ignore }
        isProbing = true
        nextProbeID += 1
        activeProbe = ProbeTicket(sessionGeneration: sessionGeneration, probeID: nextProbeID)
        return .probeSession
    }

    public mutating func resolveProbe(ticket: ProbeTicket, verdict: ProbeVerdict) -> Decision {
        // 旧探针连计数器和新探针状态都不能碰。
        guard ticket == activeProbe else { return .ignore }
        activeProbe = nil
        isProbing = false
        suspicionCount = 0
        switch verdict {
        case .alive: return .sessionAlive
        case .unauthenticated: return .sessionExpired
        case .indeterminate: return .sessionIndeterminate
        }
    }

    /// 兼容既有纯 Guard 调用点；生产探针必须传票据。
    public mutating func resolveProbe(succeeded: Bool) -> Decision {
        guard let activeProbe else { return .ignore }
        return resolveProbe(ticket: activeProbe, verdict: succeeded ? .alive : .unauthenticated)
    }

    public mutating func reset() {
        sessionGeneration += 1
        suspicionCount = 0
        isProbing = false
        activeProbe = nil
    }
}
