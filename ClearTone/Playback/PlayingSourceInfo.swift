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
    public let summary: String
    public let additionalDetails: String
}

public enum PlayingSourceFormatter {
    public static func describe(
        actualQuality: AudioQuality?,
        requestedLevel: AudioQuality.QualityLevel?,
        isFromCache: Bool,
        cacheFormat: String? = nil,
        cacheBitrateKbps: Int? = nil,
        isCaching: Bool = false,
        isPreview: Bool = false
    ) -> PlayingSourceInfo? {
        let cache: CacheHint
        let cacheLine: String
        if isCaching {
            cache = .caching
            cacheLine = "本地缓存：正在写入"
        } else if let format = cacheFormat {
            cache = .cached(format: format, bitrateKbps: cacheBitrateKbps)
            let rate = cacheBitrateKbps.flatMap { $0 > 0 ? $0 : nil }.map { " \($0) kbps" } ?? ""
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
        let hz = actualQuality?.sampleRate.flatMap { (1...768_000).contains($0) ? $0 : nil }
        let sampleRate = hz.map { "\((Double($0) / 1000).formatted(.number.precision(.fractionLength(0...3)))) kHz" }
        let bitDepth = actualQuality?.bitDepth.flatMap { (1...64).contains($0) ? "\($0) bit" : nil }
        let fallback = isFromCache ? "本地缓存" : (returnedLevel ?? request.map { "请求 \($0)" })
        guard let text = sourceText.isEmpty ? (sampleRate ?? bitDepth ?? fallback) : sourceText else { return nil }
        let origin = isFromCache ? "本地缓存" : isPreview ? "试听" : request == nil ? "本地文件" : "在线"
        var specs = [knownCodec, bitrate.map { "\($0) kbps" }, sampleRate, bitDepth].compactMap { $0 }
        if specs.isEmpty && !isFromCache { specs.append(text) }
        if actualQuality != nil || isFromCache { specs.insert(origin, at: 0) }
        let summary = specs.joined(separator: " · ")
        let extra = [
            isFromCache ? nil : request.map { "请求音质：\($0)" },
            isFromCache ? nil : returnedLevel.map { "接口音质：\($0)" },
            isFromCache || (requestedLevel == nil && !cache.isPresent) ? nil : cacheLine
        ].compactMap { $0 }.joined(separator: "\n")
        let detail = [
            actualQuality == nil && !isFromCache ? nil : "音源：\(origin)",
            sourceText.isEmpty ? nil : "\(source)：\(sourceText)",
            sampleRate.map { "采样率：\($0)" },
            bitDepth.map { "位深：\($0)" },
            extra.isEmpty ? nil : extra
        ].compactMap { $0 }.joined(separator: "\n")
        return PlayingSourceInfo(text: text, shortText: knownCodec ?? text, isFromCache: isFromCache,
                                 cache: cache, detail: detail, summary: summary, additionalDetails: extra)
    }
}
