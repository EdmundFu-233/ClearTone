import SwiftUI

/// 搜索框下拉面板：热搜 / 搜索历史 / 联想词。
///
/// 网易云的搜索框在未输入时展示热搜与历史，输入时展示联想下拉。
/// 三种状态互斥，由 `keyword` 是否为空决定。
struct SearchAssistPanel: View {
    @State private var confirmingClear = false
    let keyword: String
    let canReturn: Bool
    let onPick: (String) -> Void
    let onPickSuggestion: (SearchSuggestion) -> Void
    let onClose: () -> Void

    @ObservedObject var store: SearchAssistStore
    @Environment(\.colorScheme) var colorScheme

    private var trimmed: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Group {
            if trimmed.isEmpty { idleContent } else { suggestionPanel }
        }
        .onExitCommand { onClose() }
        .confirmationDialog("清空全部搜索历史？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { store.clearHistory() }
            Button("取消", role: .cancel) {}
        }
    }

    /// 未输入时：历史与热搜就是页面内容，直接铺在页面上，不套浮层底板。
    private var idleContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CTSpacing.xl) {
                if canReturn { returnButton }
                if !store.history.isEmpty { historySection }
                hotSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, CTSpacing.sm)
        }
    }

    private var returnButton: some View {
        Button("返回搜索结果", action: onClose)
            .buttonStyle(.link)
            .help("返回搜索结果（Esc）")
    }

    /// 输入时：联想词是盖在结果上的浮层。
    private var suggestionPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("搜索建议")
                    .font(CTTypography.captionMedium)
                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                Spacer(minLength: 0)
                if canReturn {
                    returnButton
                } else {
                    CTCloseButton(onClose: onClose)
                        .accessibilityLabel("收起搜索建议")
                }
            }
            .padding(.horizontal, CTSpacing.lg)
            .padding(.top, CTSpacing.md)

            suggestionList
        }
        .background(CTColors.panel(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: CTRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: CTRadius.medium)
                .stroke(CTColors.overlay(for: colorScheme), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    // MARK: - 联想

    @ViewBuilder
    private var suggestionList: some View {
        if store.isLoadingSuggestions && store.suggestions.isEmpty {
            HStack(spacing: CTSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("正在加载建议…").font(CTTypography.caption).foregroundStyle(.secondary)
            }
            .padding(CTSpacing.lg)
        } else if store.suggestions.isEmpty {
            Text("没有搜索建议，按回车键直接搜索")
                .font(CTTypography.caption)
                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                .padding(CTSpacing.lg)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(store.suggestions) { suggestion in
                        Button {
                            onPickSuggestion(suggestion)
                        } label: {
                            HStack(spacing: CTSpacing.md) {
                                Image(systemName: icon(for: suggestion.kind))
                                    .font(.caption)
                                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(suggestion.title)
                                        .font(CTTypography.bodyMedium)
                                        .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                                        .lineLimit(1)
                                    if let subtitle = suggestion.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(CTTypography.caption)
                                            .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Text(label(for: suggestion.kind))
                                    .font(.caption2)
                                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                            }
                            .padding(.horizontal, CTSpacing.lg)
                            .padding(.vertical, CTSpacing.sm)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 320)
        }
    }

    private func icon(for kind: SearchSuggestion.Kind) -> String {
        switch kind {
        case .song: return "music.note"
        case .artist: return "person"
        case .album: return "square.stack"
        case .playlist: return "music.note.list"
        }
    }

    private func label(for kind: SearchSuggestion.Kind) -> String {
        switch kind {
        case .song: return "单曲"
        case .artist: return "歌手"
        case .album: return "专辑"
        case .playlist: return "歌单"
        }
    }

    // MARK: - 历史

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(CTTypography.sectionTitle)
            .foregroundStyle(CTColors.textPrimary(for: colorScheme))
            .accessibilityAddTraits(.isHeader)
    }

    private let columns = [GridItem(.adaptive(minimum: 260), spacing: CTSpacing.lg)]

    private var historySection: some View {
        VStack(alignment: .leading, spacing: CTSpacing.sm) {
            HStack {
                sectionTitle("搜索历史")
                Spacer()
                Button("清空…") { confirmingClear = true }
                    .buttonStyle(.plain)
                    .font(CTTypography.caption)
                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
            }
            CTFlowLayout {
                ForEach(store.history, id: \.self) { term in
                    HStack(spacing: CTSpacing.xs) {
                        Button { onPick(term) } label: {
                            Text(term)
                                .font(CTTypography.body)
                                .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                                .lineLimit(1)
                                .frame(maxWidth: 220)
                                .fixedSize()
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button { store.removeHistory(term) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("删除")
                        .accessibilityLabel("删除搜索记录：\(term)")
                    }
                    .padding(.leading, CTSpacing.md)
                    .padding(.trailing, CTSpacing.xs)
                    .frame(height: 30)
                    .background(CTColors.panel(for: colorScheme), in: Capsule())
                }
            }
        }
    }

    // MARK: - 热搜

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: CTSpacing.sm) {
            HStack(spacing: CTSpacing.sm) {
                sectionTitle("热门搜索")
                if store.isLoadingHot { ProgressView().controlSize(.small) }
            }
            if let error = store.hotError {
                HStack(spacing: CTSpacing.md) {
                    Text(error)
                        .font(CTTypography.body)
                        .foregroundStyle(CTColors.textSecondary(for: colorScheme))
                    Button("重试") { Task { await store.loadHotTerms() } }
                }
            } else if store.hotTerms.isEmpty && !store.isLoadingHot {
                Text("暂无热门搜索")
                    .font(CTTypography.body)
                    .foregroundStyle(CTColors.textSecondary(for: colorScheme))
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 0) {
                    ForEach(Array(store.hotTerms.enumerated()), id: \.element.id) { index, term in
                        Button { onPick(term.keyword) } label: {
                            HStack(spacing: CTSpacing.md) {
                                Text("\(index + 1)")
                                    .font(CTTypography.bodyMedium)
                                    .monospacedDigit()
                                    .foregroundStyle(index < 3 ? CTColors.accent(for: colorScheme) : CTColors.textSecondary(for: colorScheme))
                                    .frame(width: 20, alignment: .trailing)
                                Text(term.keyword)
                                    .font(CTTypography.body)
                                    .foregroundStyle(CTColors.textPrimary(for: colorScheme))
                                    .lineLimit(1)
                                if let icon = term.icon, !icon.isEmpty {
                                    Text(icon)
                                        .font(.caption2)
                                        .foregroundStyle(CTColors.accent(for: colorScheme))
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(height: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("第 \(index + 1) 名，\(term.keyword)")
                    }
                }
            }
        }
    }
}
