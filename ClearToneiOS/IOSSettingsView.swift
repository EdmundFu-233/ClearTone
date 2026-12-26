import SwiftUI

struct IOSSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var player: PlayerController
    @EnvironmentObject private var store: SettingsStore
    @ObservedObject private var cache = AudioCacheManager.shared
    @AppStorage("mobileAudioCacheEnabled") private var cacheEnabled = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmLogout = false
    @State private var confirmClear = false
    @State private var isCheckingUpdates = false
    @State private var updateMessage: String?
    @State private var updatePageURL: URL?

    /// 版本号读 Info.plist（project.yml 的 MARKETING_VERSION 是唯一来源）
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "未知"
    }
    var body: some View {
        Form {
            Section("账号") {
                if let account = appState.account, appState.isLoggedIn {
                    settingValue("网易云音乐", account.nickname)
                    Button("退出登录", role: .destructive) { confirmLogout = true }
                } else { Button("登录网易云音乐") { appState.isLoginPresented = true } }
            }
            Section {
                Picker("音质", selection: $store.settings.preferredQuality) {
                    Text("自动").tag(AudioQuality.QualityLevel.unknown)
                    ForEach(AudioQuality.QualityLevel.allCases.filter { $0 != .unknown }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("记住上次播放进度", isOn: $store.settings.resumePlaybackOnLaunch)
            } header: { Text("播放") } footer: { Text("音质选「自动」时，VIP 账号使用无损，其他账号使用极高。\n开启「记住上次播放进度」后，重新打开会从上次停下的位置继续播放。") }
            Section {
                Toggle("自动缓存播放过的歌曲", isOn: $cacheEnabled)
                settingValue("已使用", cache.formattedTotalSize)
                Button("清除缓存", role: .destructive) { confirmClear = true }
            } header: { Text("缓存") } footer: { Text("缓存的歌曲可离线播放，保留 7 天，最多占用约 1.5 GB。试听片段不会缓存。") }
            Section("关于澄音") {
                settingValue("版本", appVersion)
                Button(isCheckingUpdates ? "正在检查…" : "检查更新") { checkForUpdates() }
                    .disabled(isCheckingUpdates)
                if let message = updateMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                if let url = updatePageURL {
                    Link("前往下载", destination: url)
                }
                Text("第三方网易云音乐客户端，与网易公司无关联。").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
        .onChange(of: store.settings.preferredQuality) { _, quality in player.setRequestedQuality(quality) }
        .onChange(of: cacheEnabled) { _, enabled in cache.isEnabled = enabled }
        .confirmationDialog("退出网易云音乐账号？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { Task { await appState.performLogout() } }
        }
        .confirmationDialog("清除缓存？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) { cache.clearAll() }
        } message: {
            Text("再次播放这些歌曲时需要联网。导入的本地音乐不受影响。")
        }
    }

    @ViewBuilder
    private func settingValue(_ title: String, _ value: String) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(value).foregroundStyle(.secondary)
            }.accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value)
        } else {
            LabeledContent(title, value: value)
        }
    }

    /// 检查 GitHub Releases 最新稳定版（与 Windows / macOS 同一套语义与文案）
    private func checkForUpdates() {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        updateMessage = "正在检查更新…"
        updatePageURL = nil
        Task {
            defer { isCheckingUpdates = false }
            do {
                let release = try await ReleaseChecker.latestRelease()
                guard ReleaseChecker.isNewer(release.version, than: appVersion) else {
                    updateMessage = "已是最新版本。"
                    return
                }
                if let asset = ReleaseChecker.platformAsset(in: release) {
                    updateMessage = "发现新版本 \(release.version)。"
                    updatePageURL = asset.downloadURL
                } else {
                    updateMessage = "发现新版本 \(release.version)，暂时没有 iOS 安装包。"
                    updatePageURL = release.pageURL
                }
            } catch {
                updateMessage = (error as? LocalizedError)?.errorDescription ?? "检查更新失败，请稍后重试。"
            }
        }
    }
}
