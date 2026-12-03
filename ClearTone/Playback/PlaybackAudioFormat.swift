import AVFoundation

enum PlaybackAudioFormat {
    struct Metadata: Sendable {
        let codec: String?
        let bitrateKbps: Int?
    }

    /// 读取现有 asset 的音轨元数据。AVFoundation 自行加载必要的头部和索引。
    static func inspect(
        _ asset: AVAsset, track selectedTrack: AVAssetTrack? = nil, isolation: isolated (any Actor)? = #isolation
    ) async -> Metadata? {
        do {
            let track: AVAssetTrack
            if let selectedTrack {
                track = selectedTrack
            } else {
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                guard tracks.count == 1, let first = tracks.first else { return nil }
                track = first
            }
            let descriptions = try await track.load(.formatDescriptions)
            let codecs = Set(descriptions.map { codecName(CMFormatDescriptionGetMediaSubType($0)) })
            let rate = try? await track.load(.estimatedDataRate)
            return Metadata(
                codec: codecs.count == 1 ? codecs.first ?? nil : nil,
                bitrateKbps: rate.flatMap { kilobitsPerSecond(Double($0)) }
            )
        } catch {
            return nil
        }
    }

    static func kilobitsPerSecond(_ bitsPerSecond: Double) -> Int? {
        guard bitsPerSecond.isFinite, bitsPerSecond >= 500 else { return nil }
        return Int(exactly: (bitsPerSecond / 1000).rounded())
    }

    private static func codecName(_ id: FourCharCode) -> String? {
        switch id {
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
             kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR,
             kAudioFormatMPEG4AAC_ELD_V2, kAudioFormatMPEG4AAC_Spatial: return "AAC"
        case kAudioFormatOpus: return "OPUS"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatAC3: return "AC-3"
        case kAudioFormatEnhancedAC3: return "E-AC-3"
        default: return nil
        }
    }
}
