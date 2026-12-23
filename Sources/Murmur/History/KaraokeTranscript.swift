import SwiftUI

/// Transcript that follows playback: spoken words bright, the current word
/// highlighted, upcoming words dimmed. Click any word to jump there.
/// Uses the provider's word timings, or an even spread over the clip for
/// recordings made before timings were stored.
struct KaraokeTranscript: View {
    let item: HistoryItem
    let time: TimeInterval
    /// False before playback/scrubbing has started: show plain text.
    let active: Bool
    let onSeek: (TimeInterval) -> Void

    @State private var hovered: Int?
    private static let highlight = Color(red: 0.04, green: 0.52, blue: 1.0)

    var body: some View {
        let words = Self.timedWords(for: item)
        let current = active ? words.lastIndex { $0.start <= time } : nil

        WordFlowLayout(spacing: 1, lineSpacing: 5) {
            ForEach(words.indices, id: \.self) { i in
                Text(words[i].text)
                    .font(.system(size: 15))
                    .foregroundColor(color(i, current: current))
                    .padding(.horizontal, 2)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(i == current ? Self.highlight
                                  : hovered == i ? Color.secondary.opacity(0.2) : .clear)
                    )
                    .contentShape(Rectangle())
                    .onHover { inside in hovered = inside ? i : (hovered == i ? nil : hovered) }
                    .onTapGesture { onSeek(words[i].start) }
            }
        }
    }

    private func color(_ i: Int, current: Int?) -> Color {
        guard let current else { return .primary }
        if i == current { return .white }
        return i < current ? .primary : .secondary
    }

    static func timedWords(for item: HistoryItem) -> [TimedWord] {
        if !item.words.isEmpty { return item.words }
        let tokens = item.text.split(separator: " ").map(String.init)
        let totalChars = max(1, tokens.reduce(0) { $0 + $1.count + 1 })
        let span = max(item.duration - 0.3, 0.1)
        var cursor = 0.15
        return tokens.map { token in
            let length = span * Double(token.count + 1) / Double(totalChars)
            defer { cursor += length }
            return TimedWord(text: token, start: cursor, end: cursor + length * 0.85)
        }
    }
}

/// Lays children out left-to-right, wrapping to new lines like text.
struct WordFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = proposal.width ?? rows.map(\.width).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            for (index, x) in row.items {
                subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + row.y),
                                      proposal: .unspecified)
            }
        }
    }

    private struct Row { var items: [(Int, CGFloat)] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + lineSpacing))
                x = 0
            }
            rows[rows.count - 1].items.append((i, x))
            x += size.width + spacing
            rows[rows.count - 1].width = x
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows
    }
}
