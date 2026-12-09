import SwiftUI
import Charts
import ClaudeUsageCore

/// Bar chart of how much of a limit was used per day or week, per account.
struct HistoryView: View {
    @ObservedObject var history: UsageHistory
    @ObservedObject private var store = AccountStore.shared

    @State private var accountId: String?
    @State private var limitLabel: String?
    @State private var period: UsagePeriod = .day
    @State private var showTable = false
    @State private var hovered: Date?

    private let calendar = Calendar.current

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            if buckets.allSatisfy({ $0.peak == nil }) {
                emptyState
            } else {
                summary
                if showTable { table } else { chart }
                Text("100% is one full limit window. Usage across resets adds up, so a heavy day can pass 100%.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 400)
        .onAppear(perform: fixSelection)
        .onChange(of: accountId) { _ in fixSelection() }
        .onChange(of: history.samples.count) { _ in fixSelection() }
    }

    // MARK: Data

    private var selectedAccount: String? { accountId ?? store.activeId ?? store.accounts.first?.id }

    /// Limits this account has history for, session first, in first-seen order.
    private var labels: [String] {
        var seen: [String] = []
        for s in history.samples where s.accountId == selectedAccount && !seen.contains(s.label) {
            seen.append(s.label)
        }
        return seen.sorted { ($0 == "5-hour session" ? 0 : 1) < ($1 == "5-hour session" ? 0 : 1) }
    }

    private var selectedLabel: String? { limitLabel.flatMap { labels.contains($0) ? $0 : nil } ?? labels.first }

    private var range: (from: Date, to: Date) {
        let now = Date()
        let back = period == .day
            ? calendar.date(byAdding: .day, value: -29, to: now)!
            : calendar.date(byAdding: .weekOfYear, value: -11, to: now)!
        return (back, now)
    }

    private var buckets: [UsageBucket] {
        guard let acct = selectedAccount, let label = selectedLabel else { return [] }
        let key = UsageSeriesKey(accountId: acct, label: label)
        let series = history.samples.filter { $0.seriesKey == key }
        return aggregateUsage(series, period: period, calendar: calendar, from: range.from, to: range.to)
    }

    private var unit: Calendar.Component { period == .day ? .day : .weekOfYear }

    private func bucket(at date: Date) -> UsageBucket? {
        guard let start = calendar.dateInterval(of: unit, for: date)?.start else { return nil }
        return buckets.first { $0.start == start }
    }

    private func fixSelection() {
        if let id = accountId, !store.accounts.contains(where: { $0.id == id }) { accountId = nil }
        if let l = limitLabel, !labels.contains(l) { limitLabel = nil }
    }

    // MARK: Pieces

    private var controls: some View {
        HStack(spacing: 12) {
            if store.accounts.count > 1 {
                Picker("Account", selection: Binding(get: { selectedAccount ?? "" },
                                                     set: { accountId = $0 })) {
                    ForEach(store.accounts) { Text($0.label).tag($0.id) }
                }
                .fixedSize()
            }
            Picker("Limit", selection: Binding(get: { selectedLabel ?? "" },
                                               set: { limitLabel = $0 })) {
                ForEach(labels, id: \.self) { Text($0).tag($0) }
            }
            .fixedSize()
            .disabled(labels.isEmpty)
            Spacer()
            Picker("", selection: $period) {
                Text("Day").tag(UsagePeriod.day)
                Text("Week").tag(UsagePeriod.week)
            }
            .pickerStyle(.segmented).fixedSize()
            Toggle("Table", isOn: $showTable).toggleStyle(.button)
        }
    }

    private var summary: some View {
        let withData = buckets.filter { $0.peak != nil }
        let total = buckets.reduce(0) { $0 + $1.used }
        let avg = withData.isEmpty ? 0 : total / withData.count
        let noun = period == .day ? "day" : "week"
        return HStack(spacing: 24) {
            stat("Total, last \(buckets.count) \(noun)s", "\(total)%")
            stat("Average per active \(noun)", "\(avg)%")
            stat("Highest \(noun)", "\(buckets.map(\.used).max() ?? 0)%")
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit().weight(.semibold))
        }
    }

    private var chart: some View {
        Chart {
            ForEach(buckets, id: \.start) { b in
                BarMark(x: .value(period == .day ? "Day" : "Week", b.start, unit: unit),
                        y: .value("Used", b.used),
                        width: .ratio(0.7))
                    .foregroundStyle(Color.accentColor.opacity(hovered == nil || hovered == b.start ? 1 : 0.45))
                    .cornerRadius(4)
            }
            RuleMark(y: .value("One full limit", 100))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .foregroundStyle(.secondary)
                .annotation(position: .top, alignment: .leading) {
                    Text("1 full limit").font(.caption2).foregroundStyle(.secondary)
                }
        }
        .chartYAxis {
            AxisMarks { v in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel { if let n = v.as(Int.self) { Text("\(n)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: unit, count: period == .day ? 7 : 2)) { _ in
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            let x = p.x - geo[proxy.plotAreaFrame].origin.x
                            hovered = proxy.value(atX: x, as: Date.self).flatMap { bucket(at: $0)?.start }
                        case .ended:
                            hovered = nil
                        }
                    }
                if let start = hovered, let b = bucket(at: start),
                   let x = proxy.position(forX: start) {
                    tooltip(b)
                        .position(x: min(max(geo[proxy.plotAreaFrame].origin.x + x + 20, 90),
                                         geo.size.width - 90),
                                  y: 30)
                }
            }
        }
        .frame(minHeight: 240)
    }

    private func tooltip(_ b: UsageBucket) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title(for: b.start)).font(.caption.weight(.semibold))
            Text("\(b.used)% used" + (b.used >= 100 ? String(format: " (%.1f limits)", Double(b.used) / 100) : ""))
                .font(.caption.monospacedDigit())
            Text(b.peak.map { "Peak \($0)%" } ?? "No readings").font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
    }

    private func title(for start: Date) -> String {
        if period == .day { return start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) }
        return "Week of " + start.formatted(.dateTime.day().month(.abbreviated))
    }

    private var table: some View {
        Table(buckets.reversed(), selection: .constant(Set<Date>())) {
            TableColumn(period == .day ? "Day" : "Week") { b in Text(title(for: b.start)) }
            TableColumn("Used") { b in Text("\(b.used)%").monospacedDigit() }
            TableColumn("Peak") { b in Text(b.peak.map { "\($0)%" } ?? "–").monospacedDigit() }
        }
        .frame(minHeight: 240)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar").font(.largeTitle).foregroundStyle(.secondary)
            Text("No history yet").font(.headline)
            Text("Usage is recorded from now on while Claude Usage is running. Check back after a day of use.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension UsageBucket: Identifiable {
    public var id: Date { start }
}
