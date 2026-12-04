import SwiftUI
import WidgetKit

struct WidgetBackground: View {
    var body: some View {
        LinearGradient(
            colors: [Color(red: 0.20, green: 0.20, blue: 0.56), Color(red: 0.38, green: 0.22, blue: 0.62)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

struct WidgetDestination: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    let entry: QuickEntry
    var large: Bool

    var body: some View {
        Label {
            Text(entry.title).font(large ? .headline : .subheadline.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
        } icon: {
            Image(systemName: entry.symbol)
                .font(large ? .title3 : .subheadline)
                .widgetAccentable()
        }
        .foregroundStyle(renderingMode == .fullColor && showsBackground ? Color.white : Color.primary)
        .frame(maxWidth: .infinity, minHeight: large ? 56 : 40, alignment: .leading)
        .padding(.horizontal, 8)
        .background(.primary.opacity(renderingMode == .fullColor && showsBackground ? 0.1 : 0.06),
                    in: RoundedRectangle(cornerRadius: 10))
    }
}
