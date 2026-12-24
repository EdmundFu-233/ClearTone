import SwiftUI

struct SearchResultSummary: View {
    let query: String
    let result: SearchResult

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                keyword.fixedSize()
                Spacer()
                progress.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                keyword.lineLimit(2)
                progress
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var keyword: some View {
        Text("“\(query)”").fontWeight(.semibold)
    }

    private var progress: some View {
        let count = result.loadedCount
        return Group {
            if result.hasMore && result.totalCount > count {
                Text("已加载 \(count) / \(result.totalCount)")
            } else {
                Text("已加载 \(count) 项")
            }
        }
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
}
