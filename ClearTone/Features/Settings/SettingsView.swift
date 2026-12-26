import SwiftUI
import AppKit

struct SettingsView: View {
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var helper: HelperProcessManager
    @ObservedObject private var audioCache = AudioCacheManager.shared
    @Environment(\.colorScheme) var colorScheme
    @State private var isCheckingUpdates = false
    @State private var updateMessage: String?
    @State private var updatePageURL: URL?

    /// 版本号读 Info.plist（project.yml 的 MARKETING_VERSION 是唯一来源），
    /// 不再硬编码 —— 硬编码会随发布悄悄漂移，用户看到的版本就不是装的那个。
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "未知"
    }

    /// 「自动」档位的标签里带上当前 VIP 状态解析出来的结果 ——
    /// 只写「自动」的话用户不知道开了 VIP 之后会变成什么。
    private var autoQualityLabel: String {
        let resolved = SongQualityPolicy.defaultLevel(isVIP: player.isAccountVIP)
        return player.isAccountVIP
            ? "自动（VIP \(resolved.rawValue)）"
            : "自动（\(resolved.rawValue)）"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CTSpacing.xl) {
                CTPageHeader(title: L10n.Common.settings, subtitle: "", icon: "gearshape")

                SettingsSection(title: "账号") {
                    SettingsRow(accountTitle) {
                        if appState.isLoggedIn {
                            Button("退出登录") { Task { await appState.performLogout() } }
                        } else {
                            Button("登录") { appState.isLoginPresented = true }
                        }
                    }
                }

                SettingsSection(title: L10n.Settings.appearance) {
                    SettingsRow(L10n.Settings.theme) {
                        Picker(L10n.Settings.theme, selection: $settings.settings.themeMode) {
                            ForEach(CTThemeMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Divider()
                    SettingsRow(L10n.Settings.spectrum) {
                        Picker(L10n.Settings.spectrum, selection: $settings.settings.spectrumMode) {
                            ForEach(AppSettings.SpectrumMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    }
                    Divider()
                    SettingsRow("动画性能", hint: "选择「节能」可减少正在播放页背景动画的耗电。") {
                        Picker("动画性能", selection: $settings.settings.performanceMode) {
                            ForEach(AppSettings.PerformanceMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    }
                }

                SettingsSection(title: L10n.Settings.playback) {
                    SettingsRow("默认音质", hint: "「自动」会为 VIP 账号选择无损，其他账号选择极高。也可以在播放栏为单首歌曲选择音质。") {
                        // 不用 allCases：那会把 `.unknown`（此处代表「自动」）
                        // 渲染成一个叫「未知」的选项。
                        Picker("默认音质", selection: $settings.settings.preferredQuality) {
                            Text(autoQualityLabel).tag(SongQualityPolicy.autoLevel)
                            ForEach(SongQualityPolicy.selectableLevels, id: \.self) { level in
                                Text(level.rawValue).tag(level)
                            }
                        }
                        .onChange(of: settings.settings.preferredQuality) { newValue in
                            // 统一入口：同步到播放器并对当前歌曲立即按新音质重新拉流
                            player.setRequestedQuality(newValue)
                        }
                    }
                    Divider()
                    SettingsRow(L10n.Settings.resumePlayback, hint: L10n.Settings.resumePlaybackHint) {
                        Toggle(L10n.Settings.resumePlayback, isOn: $settings.settings.resumePlaybackOnLaunch)
                    }
                    Divider()
                    SettingsRow(L10n.Settings.lyricOffset, hint: "歌词与声音不同步时，可在正在播放页调整。") {
                        Text(offsetDescription)
                            .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                            .monospacedDigit()
                    }
                }

                SettingsSection(title: "缓存") {
                    SettingsRow("缓存播放过的歌曲",
                                hint: "再次播放时打开更快，也更省流量。缓存音质为 128 kbps，保留 7 天。为歌曲单独选择音质时会在线播放，不使用缓存。") {
                        Toggle("缓存播放过的歌曲", isOn: $settings.settings.audioCacheEnabled)
                            .onChange(of: settings.settings.audioCacheEnabled) { _, newValue in
                                AudioCacheManager.shared.isEnabled = newValue
                            }
                    }
                    Divider()
                    SettingsRow("已使用 \(audioCache.formattedTotalSize)") {
                        Button("清除缓存") { audioCache.clearAll() }
                            .disabled(audioCache.totalCacheBytes == 0)
                    }
                }

                SettingsSection(title: "窗口") {
                    SettingsRow("关闭窗口时", hint: settings.settings.closeBehavior.help) {
                        Picker("关闭窗口时", selection: $settings.settings.closeBehavior) {
                            ForEach(AppSettings.CloseBehavior.allCases, id: \.self) { behavior in
                                Text(behavior.displayName).tag(behavior)
                            }
                        }
                    }
                    Divider()
                    SettingsRow("始终显示菜单栏图标") {
                        Toggle("始终显示菜单栏图标", isOn: $settings.settings.menuBarAlwaysVisible)
                    }
                    Divider()
                    SettingsRow("迷你播放器保持在最前") {
                        Toggle("迷你播放器保持在最前", isOn: $settings.settings.miniPlayerAlwaysOnTop)
                    }
                }

                SettingsSection(title: "隐私") {
                    SettingsRow("登录信息保存在", hint: credentialHint) {
                        Picker("登录信息保存在", selection: Binding(
                            get: { KeychainStore.storageMode },
                            set: { newValue in
                                KeychainStore.storageMode = newValue
                                // 只清内存缓存，已保存的凭据保持不动；
                                // 下次读取会按新位置加载，并把**另一侧**的旧凭据双向迁移过来
                                // （钥匙串 ↔ 本地文件，先写入目标成功后才删源副本）
                                KeychainStore.shared.invalidateCache()
                            }
                        )) {
                            ForEach(KeychainStore.StorageMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                    }
                }

                SettingsSection(title: L10n.Settings.about) {
                    SettingsRow("\(L10n.Common.appName) \(appVersion)",
                                hint: updateMessage ?? "第三方网易云音乐客户端，与网易公司无关联。") {
                        if let url = updatePageURL {
                            Button("前往下载") { NSWorkspace.shared.open(url) }
                        }
                        Button(isCheckingUpdates ? "正在检查…" : "检查更新") { checkForUpdates() }
                            .disabled(isCheckingUpdates)
                    }
                    Divider()
                    DisclosureGroup("诊断信息") {
                        VStack(alignment: .leading, spacing: CTSpacing.xs) {
                            Text("图形设备：\(MTLCreateSystemDefaultDevice()?.name ?? "不可用")")
                            Text("本地服务：\(String(describing: helper.state))")
                            if KeychainStore.storageMode == .plaintextFile {
                                Text("登录信息：\(PlaintextCredentialStore.shared.path)")
                            }
                        }
                        .font(CTTypography.caption)
                        .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, CTSpacing.sm)
                    }
                    .font(CTTypography.body)
                }
            }
            .frame(maxWidth: 760)
            .padding(CTSpacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(CTColors.background(for: colorScheme))
    }

    private var accountTitle: String {
        guard appState.isLoggedIn else { return "未登录" }
        let name = appState.account?.nickname ?? "已登录"
        return appState.account?.isVIP == true ? "\(name) · VIP" : name
    }

    private var credentialHint: String {
        KeychainStore.storageMode == .plaintextFile
            ? "登录信息以未加密的文件保存在这台 Mac 上。"
            : "由 macOS 加密保存。更新澄音后，系统可能会要求输入登录密码。"
    }

    /// 偏移的可读描述。与歌词页的显示规则保持一致。
    private var offsetDescription: String {
        let value = settings.settings.lyricOffset
        guard abs(value) >= 0.001 else { return "未调整" }
        return value > 0
            ? String(format: "提前 %.1f 秒", value)
            : String(format: "延后 %.1f 秒", -value)
    }

    /// 检查 GitHub Releases 最新稳定版（与 Windows 版同一套语义与文案）。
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
                    updateMessage = "发现新版本 \(release.version)，暂时没有 macOS 安装包。"
                    updatePageURL = release.pageURL
                }
            } catch {
                updateMessage = (error as? LocalizedError)?.errorDescription ?? "检查更新失败，请稍后重试。"
            }
        }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content
    @Environment(\.colorScheme) var colorScheme

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CTSpacing.md) {
            Text(title)
                .font(CTTypography.sectionTitle)
                .foregroundStyle(CTColors.textPrimary(for: colorScheme))
            VStack(alignment: .leading, spacing: CTSpacing.md) {
                content
            }
            .padding(CTSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CTColors.panel(for: colorScheme), in: RoundedRectangle(cornerRadius: CTRadius.large))
        }
    }
}

/// 设置项：左侧名称与说明，右侧控件。控件自带的标签隐藏，但 VoiceOver 仍会读出。
struct SettingsRow<Control: View>: View {
    let title: String
    let hint: String?
    let control: Control
    @Environment(\.colorScheme) private var colorScheme

    init(_ title: String, hint: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.hint = hint
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: CTSpacing.xl) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(CTTypography.body)
                    .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                if let hint {
                    Text(hint)
                        .font(CTTypography.caption)
                        .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: CTSpacing.sm) { control }
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
        }
    }
}
