import Charts
import SwiftUI

/// Spend and volume over time, from the local history database.
///
/// Forms (per the dataviz method): headline totals are stat tiles, change over time is
/// a single-series bar chart (one hue, no legend, hover tooltip), and the breakdowns are
/// tables with inline bars — so no categorical colours are implied.
struct UsageView: View {
    @ObservedObject var store: HistoryStore
    @State private var range: UsageRange = .days30
    @State private var hoveredDay: Date?

    private static let bar = Color(red: 0.04, green: 0.52, blue: 1.0)

    enum UsageRange: String, CaseIterable, Identifiable {
        case days7 = "7 Days", days30 = "30 Days", days90 = "90 Days", all = "All Time"
        var id: String { rawValue }
        var days: Int? { switch self { case .days7: 7; case .days30: 30; case .days90: 90; case .all: nil } }
    }

    private var items: [HistoryItem] {
        guard let days = range.days else { return store.items }
        let cutoff = Calendar.current.date(byAdding: .day, value: -(days - 1), to: Calendar.current.startOfDay(for: Date()))!
        return store.items.filter { $0.createdAt >= cutoff }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Picker("Range", selection: $range) {
                    ForEach(UsageRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                tiles
                dailyChart
                HStack(alignment: .top, spacing: 20) {
                    breakdown("By model", rows: group { $0.modelName ?? "Unknown" })
                    breakdown("By app", rows: group { $0.appName ?? "No app" }, limit: 8)
                }
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 640, minHeight: 520)
    }

    // MARK: Tiles

    private var tiles: some View {
        let audio = items.reduce(0) { $0 + $1.duration }
        let cost = items.reduce(0) { $0 + ($1.cost ?? 0) }
        let words = items.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        return HStack(spacing: 12) {
            StatTile(label: "Spend", value: Money.format(cost),
                     detail: items.isEmpty ? "—" : "\(Money.format(cost / Double(items.count))) per dictation")
            StatTile(label: "Audio transcribed", value: Self.duration(audio),
                     detail: "\(items.count) dictation\(items.count == 1 ? "" : "s")")
            StatTile(label: "Words", value: words.formatted(),
                     detail: audio > 0 ? "\(Int(Double(words) / (audio / 60))) wpm average" : "—")
        }
    }

    // MARK: Daily chart

    private struct Day: Identifiable {
        let date: Date
        let cost: Double
        let count: Int
        let audio: Double
        var id: Date { date }
    }

    private var days: [Day] {
        let cal = Calendar.current
        let grouped = Dictionary(grouping: items) { cal.startOfDay(for: $0.createdAt) }
        let today = cal.startOfDay(for: Date())
        let span = range.days ?? max(1, (grouped.keys.min().map { cal.dateComponents([.day], from: $0, to: today).day ?? 0 } ?? 0) + 1)
        return (0..<span).reversed().map { offset in
            let date = cal.date(byAdding: .day, value: -offset, to: today)!
            let list = grouped[date] ?? []
            return Day(date: date, cost: list.reduce(0) { $0 + ($1.cost ?? 0) },
                       count: list.count, audio: list.reduce(0) { $0 + $1.duration })
        }
    }

    private var dailyChart: some View {
        let data = days
        let hovered = data.first { $0.date == hoveredDay }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Daily spend").font(.headline)
            Chart(data) { day in
                BarMark(x: .value("Day", day.date, unit: .day), y: .value("Spend", day.cost))
                    .foregroundStyle(Self.bar.opacity(hovered == nil || hovered?.date == day.date ? 1 : 0.45))
                    .cornerRadius(4)
                if let hovered, hovered.date == day.date {
                    RuleMark(x: .value("Day", day.date, unit: .day))
                        .foregroundStyle(Color.secondary.opacity(0.25))
                        .zIndex(-1)
                        .annotation(position: .top, alignment: .center, spacing: 4,
                                    overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            tooltip(hovered)
                        }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(Color.secondary.opacity(0.15))
                    AxisValueLabel { if let v = value.as(Double.self) { Text(Money.format(v)) } }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                guard let plot = proxy.plotFrame else { return }
                                let origin = geo[plot].origin
                                if let date: Date = proxy.value(atX: point.x - origin.x) {
                                    hoveredDay = Calendar.current.startOfDay(for: date)
                                }
                            case .ended:
                                hoveredDay = nil
                            }
                        }
                }
            }
            .frame(height: 220)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        }
    }

    private func tooltip(_ day: Day) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(day.date.formatted(date: .abbreviated, time: .omitted)).font(.caption.weight(.semibold))
            Text("\(Money.format(day.cost)) · \(day.count) dictation\(day.count == 1 ? "" : "s")")
            Text(Self.duration(day.audio) + " of audio")
        }
        .font(.caption)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.secondary.opacity(0.2)))
    }

    // MARK: Breakdowns

    private struct Row: Identifiable {
        let name: String
        let count: Int
        let audio: Double
        let cost: Double
        var id: String { name }
    }

    private func group(_ key: (HistoryItem) -> String) -> [Row] {
        Dictionary(grouping: items, by: key)
            .map { Row(name: $0.key, count: $0.value.count,
                       audio: $0.value.reduce(0) { $0 + $1.duration },
                       cost: $0.value.reduce(0) { $0 + ($1.cost ?? 0) }) }
            .sorted { $0.cost == $1.cost ? $0.count > $1.count : $0.cost > $1.cost }
    }

    private func breakdown(_ title: String, rows all: [Row], limit: Int = 20) -> some View {
        var rows = Array(all.prefix(limit))
        if all.count > limit {
            let rest = all.dropFirst(limit)
            rows.append(Row(name: "Other", count: rest.reduce(0) { $0 + $1.count },
                            audio: rest.reduce(0) { $0 + $1.audio }, cost: rest.reduce(0) { $0 + $1.cost }))
        }
        let maxCost = rows.map(\.cost).max() ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(row.name).lineLimit(1)
                            Spacer()
                            Text(Money.format(row.cost)).monospacedDigit()
                        }
                        .font(.system(size: 13))
                        GeometryReader { geo in
                            Capsule().fill(Self.bar)
                                .frame(width: maxCost > 0 ? max(3, geo.size.width * row.cost / maxCost) : 3)
                        }
                        .frame(height: 4)
                        Text("\(row.count) dictation\(row.count == 1 ? "" : "s") · \(Self.duration(row.audio))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 9)
                    if row.id != rows.last?.id { Divider() }
                }
                if rows.isEmpty {
                    Text("No dictations in this range").foregroundColor(.secondary).padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        if s >= 60 { return "\(s / 60)m \(s % 60)s" }
        return "\(s)s"
    }
}

private struct StatTile: View {
    let label: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(value).font(.system(size: 26, weight: .semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}
