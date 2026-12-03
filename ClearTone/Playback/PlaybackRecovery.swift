import AudioToolbox
import AVFoundation
import Network

/// 每次用户发起的播放共享一份预算，包括后续重建的 AVPlayerItem。
struct PlaybackRecovery {
    static let stallTimeout: Duration = .seconds(15)
    static let maxAttempts = 3
    private(set) var attempts = 0

    func delay(for error: MusicError) -> Duration? {
        guard error.isRetryable, attempts < Self.maxAttempts else { return nil }
        switch error {
        case .rateLimited, .apiError(429, _): return .seconds(10 * (attempts + 1))
        default: return .seconds(1 << attempts)
        }
    }

    mutating func consumeAttempt() { attempts += 1 }
}

@MainActor
final class PlaybackNetworkMonitor {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        monitor.pathUpdateHandler = { path in
            let online = path.status != .unsatisfied
            Task { @MainActor in onChange(online) }
        }
        monitor.start(queue: DispatchQueue(label: "ClearTone.PlaybackNetwork"))
    }

    deinit { monitor.cancel() }
}

enum PlaybackItemError {
    static func classify(_ error: Error?, isCache: Bool, isRemote: Bool, httpStatus: Int? = nil) -> MusicError {
        if let error = error as? MusicError { return error }
        var chain: [NSError] = []
        var cause = error.map { $0 as NSError }
        while let current = cause, chain.count < 8 {
            chain.append(current)
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let urlErrors = chain.filter { $0.domain == NSURLErrorDomain }
        let avCodes = chain.filter { $0.domain == AVFoundationErrorDomain }.compactMap { AVError.Code(rawValue: $0.code) }
        if (error as? CancellationError) != nil || urlErrors.contains(where: { $0.code == NSURLErrorCancelled }) {
            return .cancelled
        }
        #if os(iOS)
        if avCodes.contains(where: { [.operationInterrupted, .mediaServicesWereReset, .sessionWasInterrupted].contains($0) }) {
            return .unknown("音频播放被系统中断，请恢复播放")
        }
        #endif
        if avCodes.contains(.decoderTemporarilyUnavailable) {
            return .unknown("音频解码器暂时不可用，请恢复播放")
        }
        for urlError in urlErrors {
            if let mapped = MusicError.normalizeURLError(.init(rawValue: urlError.code), helperBacked: false) {
                return mapped
            }
        }

        if isRemote {
            if let status = httpStatus, let mapped = streamHTTPError(status) { return mapped }
            for cause in chain where cause.domain == "CoreMediaErrorDomain" && (-599 ... -400).contains(cause.code) {
                if let mapped = streamHTTPError(-cause.code) { return mapped }
            }
            if avCodes.contains(.contentIsNotAuthorized) || avCodes.contains(.contentIsUnavailable) {
                return .streamURLInvalid
            }
            if error == nil || avCodes.contains(where: { [.failedToLoadMediaData, .serverIncorrectlyConfigured, .unknown].contains($0) }) {
                return .playbackStalled
            }
        }
        let missingFile = chain.contains {
            ($0.domain == NSCocoaErrorDomain && $0.code == NSFileReadNoSuchFileError)
                || ($0.domain == NSURLErrorDomain && $0.code == NSURLErrorFileDoesNotExist)
        }
        if isCache {
            let rejectedMedia = avCodes.contains {
                [.decodeFailed, .invalidSourceMedia, .fileFormatNotRecognized, .fileFailedToParse,
                 .undecodableMediaData, .failedToParse].contains($0)
            }
            let invalidAudioFile = chain.contains {
                $0.domain == NSOSStatusErrorDomain && [
                    Int(kAudioFileUnsupportedFileTypeError), Int(kAudioFileInvalidChunkError), Int(kAudioFileInvalidFileError)
                ].contains($0.code)
            }
            if missingFile || rejectedMedia || invalidAudioFile { return .damagedAudioCache }
        }
        if missingFile { return .fileNotFound }
        return error.map { MusicError.from($0) } ?? .unknown("播放中断")
    }

    static func streamHTTPError(_ status: Int) -> MusicError? {
        if [401, 403, 404, 410].contains(status) { return .streamURLInvalid }
        if status == 429 { return .rateLimited }
        if (500...599).contains(status) { return .apiError(code: status, message: "音频服务器暂时不可用") }
        return nil
    }
}
