import SwiftUI
import WidgetKit

struct QuickEntry: Identifiable, Sendable {
    let link: ClearToneDeepLink
    let title: String
    let symbol: String

    var id: String { link.rawValue }

    static let discover = QuickEntry(link: .discover, title: "发现", symbol: "sparkles")
    static let all: [QuickEntry] = [
        discover,
        QuickEntry(link: .search, title: "搜索", symbol: "magnifyingglass"),
        QuickEntry(link: .library, title: "资料库", symbol: "music.note.list"),
        QuickEntry(link: .nowPlaying, title: "正在播放", symbol: "play.circle.fill"),
        QuickEntry(link: .settings, title: "设置", symbol: "gearshape"),
    ]
}

struct ClearToneEntry: TimelineEntry {
    let date: Date
}

struct ClearToneWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClearToneEntry { ClearToneEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (ClearToneEntry) -> Void) {
        completion(ClearToneEntry(date: .now))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ClearToneEntry>) -> Void) {
        completion(Timeline(entries: [ClearToneEntry(date: .now)], policy: .never))
    }
}

struct ClearToneQuickEntryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ClearToneQuickEntry", provider: ClearToneWidgetProvider()) { _ in
            ClearToneWidgetView()
                .containerBackground(for: .widget) { WidgetBackground() }
        }
        .configurationDisplayName("澄音快捷入口")
        .description("小组件打开发现。中号和大号还可打开搜索、资料库、播放器和设置。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct ClearToneWidgets: WidgetBundle {
    var body: some Widget { ClearToneQuickEntryWidget() }
}

private struct ClearToneWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .systemMedium:
            destinationGrid(columns: 3, large: false)
        case .systemLarge:
            VStack(alignment: .leading, spacing: 12) {
                Label("澄音", systemImage: "waveform").font(.headline)
                destinationGrid(columns: 2, large: true)
            }.frame(maxHeight: .infinity, alignment: .top)
        default:
            VStack(alignment: .leading, spacing: 10) {
                Label("澄音", systemImage: "waveform").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                WidgetDestination(entry: .discover, large: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("澄音，打开发现")
            .widgetURL(ClearToneDeepLink.discover.url)
        }
    }

    private func destinationGrid(columns: Int, large: Bool) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(QuickEntry.all) { entry in
                Link(destination: entry.link.url) {
                    WidgetDestination(entry: entry, large: large)
                }
                .accessibilityLabel("打开\\(entry.title)")
            }
        }
    }
}

#Preview(as: .systemSmall) {
    ClearToneQuickEntryWidget()
} timeline: {
    ClearToneEntry(date: .now)
}

#Preview(as: .systemMedium) {
    ClearToneQuickEntryWidget()
} timeline: {
    ClearToneEntry(date: .now)
}

#Preview(as: .systemLarge) {
    ClearToneQuickEntryWidget()
} timeline: {
    ClearToneEntry(date: .now)
}
