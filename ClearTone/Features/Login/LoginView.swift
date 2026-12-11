import SwiftUI

/// 二维码登录视图
struct LoginView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) var colorScheme

    @State private var qrImage: NSImage?
    @State private var status: QRLoginStatus = .waitingScan
    @State private var qrKey: String?
    @State private var pollingTask: Task<Void, Never>?
    @State private var autoRefreshTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var qrGeneration = 0
    @StateObject private var loginSession = MobileLoginSession()

    private let provider = NeteaseProvider.shared

    var body: some View {
        VStack(spacing: 0) {
            // 标题 + 关闭
            CTSheetHeader(title: L10n.Login.title) { dismiss() }

            Divider()

            VStack(spacing: CTSpacing.xl) {
                // 二维码区域
                ZStack {
                    RoundedRectangle(cornerRadius: CTRadius.medium)
                        .fill(CTColors.panel(for: colorScheme))
                        .frame(width: 240, height: 240)

                    if let qrImage = qrImage {
                        Image(nsImage: qrImage)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .frame(width: 220, height: 220)

                        // 过期遮罩
                        if case .expired = status {
                            RoundedRectangle(cornerRadius: CTRadius.medium)
                                .fill(.black.opacity(0.7))
                                .frame(width: 220, height: 220)
                            VStack {
                                Image(systemName: "arrow.clockwise")
                                    .font(.title)
                                Text(L10n.Login.expired)
                                    .font(CTTypography.caption)
                            }
                            .foregroundStyle(.white)
                            .onTapGesture { refreshQRCode() }
                        }
                    } else if let error = errorMessage {
                        VStack(spacing: CTSpacing.sm) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.largeTitle)
                                .foregroundStyle(CTColors.accent(for: colorScheme))
                            Text(error)
                                .font(CTTypography.caption)
                                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                                .multilineTextAlignment(.center)
                            Button(L10n.Common.retry) { refreshQRCode() }
                                .buttonStyle(.borderedProminent)
                        }
                        .padding()
                    } else {
                        ProgressView()
                            .scaleEffect(1.5)
                    }
                }

                // 状态提示
                VStack(spacing: CTSpacing.sm) {
                    Text(statusText)
                        .font(CTTypography.body)
                        .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                    if case .failed = status {
                        Button(L10n.Common.retry) { refreshQRCode() }
                            .buttonStyle(.bordered)
                    }
                }

                // 说明
                Text(L10n.Login.scanPrompt)
                    .font(CTTypography.caption)
                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))

                Spacer()
                }
            .padding(CTSpacing.xxl)
        }
        .frame(width: 400, height: 600)
        .background(CTColors.background(for: colorScheme))
        .onAppear { refreshQRCode() }
        .onDisappear {
            cancelPolling()
            autoRefreshTask?.cancel()
            autoRefreshTask = nil
        }
    }

    private var statusText: String {
        switch status {
        case .waitingScan: return L10n.Login.waitingScan
        case .scannedWaitingConfirm: return L10n.Login.scanned
        case .success: return L10n.Login.success
        case .expired: return L10n.Login.expired
        case .failed(let msg): return "\(L10n.Login.failed): \(msg)"
        }
    }

    private func refreshQRCode() {
        cancelPolling()
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        errorMessage = nil
        qrImage = nil
        qrKey = nil
        status = .waitingScan
        qrGeneration &+= 1
        let generation = qrGeneration

        pollingTask = Task {
            do {
                let key = try await provider.fetchQRCodeKey()
                guard generation == qrGeneration, !Task.isCancelled else { return }
                qrKey = key

                let imageURL = try await provider.fetchQRCodeImage(key: key)
                let (data, _) = try await URLSession.shared.data(from: imageURL)
                guard generation == qrGeneration, !Task.isCancelled else { return }
                if let image = NSImage(data: data) {
                    qrImage = image
                }

                // 开始轮询
                await pollStatus(key: key, generation: generation)
            } catch {
                if generation == qrGeneration, !Task.isCancelled {
                    errorMessage = error.ctUserMessage
                }
            }
        }
    }

    private func pollStatus(key: String, generation: Int) async {
        var retryCount = 0
        let maxRetries = 60 // 最多轮询 2 分钟

        while !Task.isCancelled && retryCount < maxRetries {
            do {
                let status = try await provider.checkQRCodeStatus(key: key)
                guard generation == qrGeneration, key == qrKey, !Task.isCancelled else { return }
                self.status = status

                switch status {
                case .success(let cookie):
                    // 扫码响应只提供待验证的临时 Cookie。先在新会话里取匹配账号，
                    // 凭据成对落盘成功后才发布 account；绝不让旧二维码的迟到响应提交身份。
                    await loginSession.login(cookie: cookie)
                    guard generation == qrGeneration, key == qrKey, !Task.isCancelled else { return }
                    if let account = loginSession.account {
                        self.status = .success(cookie: cookie)
                        appState.didLogin(account: account)
                        dismiss()
                    } else {
                        let message = loginSession.errorMessage ?? "账号验证失败，请刷新二维码后重试"
                        self.status = .failed(message)
                        errorMessage = message
                    }
                    return
                case .expired:
                    // 过期后自动更换新二维码，无需手动点击
                    scheduleAutoRefresh()
                    return
                case .failed:
                    return
                default:
                    break
                }

                retryCount += 1
                // 退避策略：前 10 次每 1 秒，之后每 2 秒
                let delay: UInt64 = retryCount < 10 ? 1_000_000_000 : 2_000_000_000
                try await Task.sleep(nanoseconds: delay)
            } catch {
                retryCount += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }

        if retryCount >= maxRetries {
            status = .expired
        }
    }

    /// 过期后延迟自动刷新，避免与原轮询任务竞争
    private func scheduleAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            refreshQRCode()
        }
    }

    private func cancelPolling() {
        qrGeneration &+= 1
        pollingTask?.cancel()
        pollingTask = nil
        loginSession.cancel()
    }
}
