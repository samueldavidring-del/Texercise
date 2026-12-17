import SwiftUI
import Charts

/// The headline chart on History: net points (earned minus screen time).
/// 7D and 30D show one bar per day. 90D shows one bar per week, as a daily
/// average so a partial week isn't drawn as a drop.
struct PointsChartCard: View {
    let range: ChartRange

    @EnvironmentObject var healthStore: HealthStore
    @EnvironmentObject var exerciseStore: ExerciseStore
    @EnvironmentObject var screenTimeStore: ScreenTimeStore
    @EnvironmentObject var pointSettings: PointSettingsStore

    @State private var selectedID: String? = nil

    private let calendar = Calendar.current

    // MARK: - Data

    private struct Bar: Identifiable {
        let id: String          // unique per day/week, used as the x value
        let axisLabel: String
        let title: String
        let earned: Int
        let spent: Int

        var net: Int { earned - spent }
    }

    private struct ChartData {
        let bars: [Bar]
        let average: Int
    }

    private var dayCount: Int {
        switch range {
        case .sevenDays:  return 7
        case .thirtyDays: return 30
        case .ninetyDays: return 90
        }
    }

    private func formatter(_ format: String) -> DateFormatter {
        let df = DateFormatter()
        df.dateFormat = format
        return df
    }

    private func weekStart(for date: Date) -> Date {
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return calendar.date(from: components) ?? date
    }

    private func average(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        return Int((Double(values.reduce(0, +)) / Double(values.count)).rounded())
    }

    private func makeData() -> ChartData {
        let today = calendar.startOfDay(for: Date())
        let days: [Date] = (0..<dayCount).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today)
        }
        let points = PointsStore.pointsByDay(
            days: days,
            healthStore: healthStore,
            exerciseStore: exerciseStore,
            screenTimeStore: screenTimeStore,
            settings: pointSettings.settings
        )

        // Today is still in progress, so it's drawn but left out of the average.
        let finishedNets: [Int] = days.filter { $0 < today }.map { points[$0]?.net ?? 0 }

        let idFormatter = formatter("yyyy-MM-dd")
        var bars: [Bar] = []

        if range == .ninetyDays {
            let shortFormatter = formatter("MMM d")
            let weeks = Dictionary(grouping: days) { weekStart(for: $0) }
            for week in weeks.keys.sorted() {
                let weekPoints: [DailyPoints] = (weeks[week] ?? []).compactMap { points[$0] }
                let label = shortFormatter.string(from: week)
                bars.append(Bar(
                    id: idFormatter.string(from: week),
                    axisLabel: label,
                    title: "Week of \(label), per day",
                    earned: average(weekPoints.map { $0.earned }),
                    spent: average(weekPoints.map { $0.screen })
                ))
            }
        } else {
            let axisFormatter = formatter(range == .sevenDays ? "EEE" : "MMM d")
            let titleFormatter = formatter("EEE, MMM d")
            for day in days {
                bars.append(Bar(
                    id: idFormatter.string(from: day),
                    axisLabel: axisFormatter.string(from: day),
                    title: day == today ? "Today so far" : titleFormatter.string(from: day),
                    earned: points[day]?.earned ?? 0,
                    spent: points[day]?.screen ?? 0
                ))
            }
        }

        return ChartData(bars: bars, average: average(finishedNets))
    }

    private func axisIDs(_ bars: [Bar]) -> [String] {
        let step: Int
        switch range {
        case .sevenDays:  step = 1
        case .thirtyDays: step = 7
        case .ninetyDays: step = 3
        }
        return bars.enumerated().compactMap { index, bar in
            index % step == 0 ? bar.id : nil
        }
    }

    private func signed(_ value: Int) -> String {
        value > 0 ? "+\(value)" : "\(value)"
    }

    private func barColor(_ bar: Bar) -> Color {
        let base: Color = bar.net >= 0 ? .green : .red
        return selectedID == nil || selectedID == bar.id ? base : base.opacity(0.35)
    }

    // MARK: - Body

    var body: some View {
        let data = makeData()
        let selected = data.bars.first { $0.id == selectedID }
        let headline = selected?.net ?? data.average

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Net Points")
                        .font(.headline)
                    Spacer()
                    if range == .ninetyDays {
                        Text("Daily average by week")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Text(signed(headline))
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(headline >= 0 ? .green : .red)

                if let selected {
                    Text("\(selected.title) · \(selected.earned) earned, \(selected.spent) spent")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Average per day, not counting today")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            chart(data.bars)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(16)
        .padding(.horizontal)
        .onChange(of: range) {
            selectedID = nil
        }
    }

    // MARK: - Chart

    private func chart(_ bars: [Bar]) -> some View {
        let axisLabels: [String: String] = Dictionary(
            bars.map { ($0.id, $0.axisLabel) },
            uniquingKeysWith: { first, _ in first }
        )

        return Chart {
            ForEach(bars) { bar in
                BarMark(
                    x: .value("Period", bar.id),
                    y: .value("Net points", bar.net)
                )
                .foregroundStyle(barColor(bar))
                .cornerRadius(4)
                .accessibilityLabel(bar.title)
                .accessibilityValue("\(bar.net) net points")
            }

            RuleMark(y: .value("Zero", 0))
                .foregroundStyle(Color.secondary.opacity(0.6))
                .lineStyle(StrokeStyle(lineWidth: 1))
                .accessibilityHidden(true)
        }
        .chartXAxis {
            AxisMarks(values: axisIDs(bars)) { value in
                AxisValueLabel {
                    if let id = value.as(String.self) {
                        Text(axisLabels[id] ?? "")
                            .font(.caption2)
                            .fixedSize()
                    }
                }
            }
        }
        .chartYAxis { AxisMarks(position: .leading) }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let originX = geo[proxy.plotAreaFrame].origin.x
                        if let id: String = proxy.value(atX: location.x - originX) {
                            selectedID = selectedID == id ? nil : id
                        }
                    }
            }
        }
        .frame(height: 220)
    }
}
