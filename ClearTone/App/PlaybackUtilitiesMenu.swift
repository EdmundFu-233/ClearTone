import SwiftUI

/// 倍速 + 睡眠定时器菜单。
///
/// 两个功能放一个菜单里，因为它们都是「播放参数」而不是「导航」，
/// 而且都用频率很低 —— 各占一个播放栏图标位不值。
///
/// 倍速在非 1.0x 时给播放栏加一个倍率徽标，睡眠定时器在倒计时中
/// 显示剩余时间 —— 否则设完之后就没有任何可见反馈，用户会以为没生效。
struct PlaybackUtilitiesMenu: View {
    @EnvironmentObject var player: PlayerController
    @Environment(\.colorScheme) var colorScheme

    /// 睡眠定时器档位。与网易云一致给常用值，不做连续输入。
    private static let sleepMinutes: [Double] = [15, 30, 45, 60, 90, 120]

    var body: some View {
        if let end = player.sleepTimerEndDate {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                menu(remaining: ceil(max(0, end.timeIntervalSince(context.date))))
            }
        } else {
            menu(remaining: 0)
        }
    }

    private func menu(remaining: TimeInterval) -> some View {
        Menu {
            Section("播放速度") {
                ForEach(PlayerController.availableRates, id: \.self) { rate in
                    Button {
                        player.setPlaybackRate(rate)
                    } label: {
                        // 勾选而不是高亮：和系统播放器一致
                        if abs(player.playbackRate - rate) < 0.01 {
                            Label(rateLabel(rate), systemImage: "checkmark")
                        } else {
                            Text(rateLabel(rate))
                        }
                    }
                }
            }

            Divider()

            Section("睡眠定时") {
                if player.sleepTimerEndDate != nil {
                    Button("关闭定时（剩余 \(Self.remainingLabel(remaining))）") {
                        player.cancelSleepTimer()
                    }
                }
                ForEach(Self.sleepMinutes, id: \.self) { minutes in
                    Button("\(Int(minutes)) 分钟后暂停") {
                        player.setSleepTimer(minutes: minutes)
                    }
                }
            }
        } label: {
            // 有非默认状态时给出可见反馈
            Group {
            if player.sleepTimerEndDate != nil {
                HStack(spacing: 3) {
                    Image(systemName: "moon.zzz.fill")
                    Text(Self.remainingLabel(remaining))
                        .font(.caption2)
                        .monospacedDigit()
                }
            } else if player.isRateAdjusted {
                Text(player.playbackRateLabel)
                    .font(.caption)
                    .monospacedDigit()
            } else {
                Image(systemName: "gauge.with.dots.needle.33percent")
            }
            }
            // 颜色要写在标签内：borderlessButton 样式的菜单会忽略外层颜色，一律用窗口强调色
            .foregroundStyle(
                (player.isRateAdjusted || player.sleepTimerEndDate != nil)
                    ? CTColors.accent(for: colorScheme)
                    : CTColors.textSecondary(for: colorScheme)
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 44)
        .fixedSize()
        .help("播放速度与睡眠定时")
        .accessibilityLabel("播放速度与睡眠定时")
        .accessibilityValue(player.sleepTimerEndDate == nil
            ? player.playbackRateLabel : "\(player.playbackRateLabel)，剩余 \(Self.remainingLabel(remaining))")
    }

    private func rateLabel(_ rate: Float) -> String {
        abs(rate - 1.0) < 0.01 ? "正常（1×）" : PlayerController.rateLabel(rate)
    }

    /// 「1 小时 5 分」/「12 分 30 秒」/「45 秒」
    static func remainingLabel(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)时\(minutes)分" }
        if minutes > 0 { return "\(minutes)分\(secs)秒" }
        return "\(secs)秒"
    }
}
