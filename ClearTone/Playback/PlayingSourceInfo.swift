import Foundation

public enum CacheHint: Equatable, Sendable {
    case none
    case caching
    case cached(format: String, bitrateKbps: Int?)

    public var isPresent: Bool { self != .none }
}

public struct PlayingSourceInfo: Equatable, Sendable {
    public let text: String
    public let shortText: String
    public let isFromCache: Bool
    public let cache: CacheHint
    public let detail: String
}

public enum PlayingSourceFormatter {
    public static func describe(
        actualQuality: AudioQuality?,
        requestedLevel: AudioQuality.QualityLevel?,
        isFromCache: Bool,
        cacheFormat: String? = nil,
        cacheBitrateKbps: Int? = nil,
        isCaching: Bool = false
    ) -> PlayingSourceInfo? {
        let cache: CacheHint
        let cacheLine: String
        if isCaching {
            cache = .caching
            cacheLine = "本地缓存：正在写入"
        } else if let format = cacheFormat {
            cache = .cached(format: format, bitrateKbps: cacheBitrateKbps)
            let rate = cacheBitrateKbps.map { " \($0) kbps" } ?? ""
            cacheLine = "本地缓存：\(format)\(rate)"
        } else {
            cache = .none
            cacheLine = "本地缓存：无"
        }

        let request = requestedLevel.flatMap { $0 == .unknown ? nil : $0.rawValue }
        let codec = actualQuality?.codec?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let knownCodec = codec.flatMap { $0.isEmpty ? nil : $0 }
        let bitrate = actualQuality?.bitrate.flatMap { $0 > 0 ? $0 : nil }
        let sourceText = [knownCodec, bitrate.map { "\($0)k" }]
            .compactMap { $0 }.joined(separator: " ")
        let source = isFromCache ? "正在播放本地缓存" : "当前音轨"
        let returnedLevel = actualQuality.flatMap { $0.level == .unknown ? nil : $0.level.rawValue }
        let text = sourceText.isEmpty ? (isFromCache ? source : (returnedLevel ?? request.map { "请求 \($0)" })) : sourceText
        guard let text else { return nil }
        let detail = [
            request.map { "请求音质：\($0)" },
            returnedLevel.map { "接口音质：\($0)" },
            sourceText.isEmpty ? nil : "\(source)：\(sourceText)",
            isFromCache || (requestedLevel == nil && !cache.isPresent) ? nil : cacheLine
        ].compactMap { $0 }.joined(separator: "\n")
        return PlayingSourceInfo(text: text, shortText: knownCodec ?? text, isFromCache: isFromCache, cache: cache, detail: detail)
    }
}
