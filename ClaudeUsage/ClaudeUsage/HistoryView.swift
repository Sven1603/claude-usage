import SwiftUI
import Charts
import ClaudeUsageCore

/// Bar chart of how much of a limit was used per day or week, per account.
/// For a weekly limit, "Week" means the account's own rolling window (reset to
/// reset), showing how far it got and whether it hit the limit.
/// Accounts are identified by their claude.ai org, so history survives signing
/// out and back in; signed-out accounts stay listed.
struct HistoryView: View {
    @ObservedObject var history: UsageHistory
    @ObservedObject var model: UsageModel

    @State private var ownerId: String?
    @State private var limitLabel: String?
    @State private var period: UsagePeriod = .day
    @State private var showTable = false
    @State private var hovered: Date?
    @State private var hoveredWindow: Date?

    private let calendar = Calendar.current

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            if showWindows {
                if windows.isEmpty {
                    emptyState
                } else {
                    windowSummary
                    if showTable { windowTable } else { windowChart }
                    Text("Each bar is one weekly window for this account, from reset to reset. Orange means the limit was hit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if buckets.allSatisfy({ $0.peak == nil }) {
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
        .onChange(of: ownerId) { _ in fixSelection() }
        .onChange(of: history.samples.count) { _ in fixSelection() }
    }

    // MARK: Data

    private var owners: [HistoryOwner] { historyOwners(history.samples) }

    /// The monitor currently tracking an owner, if it is signed in here.
    private func monitor(for owner: HistoryOwner) -> AccountMonitor? {
        if let org = owner.orgUUID,
           let m = model.monitors.first(where: { $0.trackedOrgUUID == org }) { return m }
        return model.monitors.first { owner.accountIds.contains($0.accountId) && owner.orgUUID == nil }
    }

    private func name(for owner: HistoryOwner) -> String {
        if let m = monitor(for: owner) { return m.label }
        return (owner.orgName ?? "Unknown account") + " (signed out)"
    }

    /// The picked owner, else the one shown in the menu bar, else the first.
    private var selectedOwner: String? {
        if let id = ownerId, owners.contains(where: { $0.id == id }) { return id }
        if let active = model.active,
           let o = owners.first(where: { monitor(for: $0)?.accountId == active.accountId }) { return o.id }
        return owners.first?.id
    }

    /// Limits this owner has history for, session first, in first-seen order.
    private var labels: [String] {
        var seen: [String] = []
        for s in history.samples where s.owner == selectedOwner && !seen.contains(s.label) {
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

    private var series: [UsageSample] {
        guard let owner = selectedOwner, let label = selectedLabel else { return [] }
        let key = UsageSeriesKey(owner: owner, label: label)
        return history.samples.filter { $0.seriesKey == key }
    }

    private var buckets: [UsageBucket] {
        aggregateUsage(series, period: period, calendar: calendar, from: range.from, to: range.to)
    }

    // MARK: Weekly windows

    private static let weekLength: TimeInterval = 7 * 24 * 3600

    /// A weekly limit's week view shows its own windows, not calendar weeks.
    private var showWindows: Bool {
        period == .week && series.first.map { $0.kind.hasPrefix("weekly") } == true
    }

    /// Windows of the last 12 weeks that have a known reset time, oldest first.
    private var windows: [LimitWindow] {
        limitWindows(series).filter { ($0.end ?? .distantPast) > range.from }
    }

    private func span(_ w: LimitWindow) -> (start: Date, end: Date)? {
        guard let end = w.end, let start = w.start(length: Self.weekLength) else { return nil }
        return (start, end)
    }

    private func window(at date: Date) -> LimitWindow? {
        windows.first { span($0).map { $0.start <= date && date < $0.end } ?? false }
    }

    private var unit: Calendar.Component { period == .day ? .day : .weekOfYear }

    private func bucket(at date: Date) -> UsageBucket? {
        guard let start = calendar.dateInterval(of: unit, for: date)?.start else { return nil }
        return buckets.first { $0.start == start }
    }

    private func fixSelection() {
        if let id = ownerId, !owners.contains(where: { $0.id == id }) { ownerId = nil }
        if let l = limitLabel, !labels.contains(l) { limitLabel = nil }
    }

    // MARK: Pieces

    private var controls: some View {
        HStack(spacing: 10) {
            if owners.count > 1 {
                Picker("Account", selection: Binding(get: { selectedOwner ?? "" },
                                                     set: { ownerId = $0 })) {
                    ForEach(owners) { Text(name(for: $0)).tag($0.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                .help("Account")
            }
            Picker("Limit", selection: Binding(get: { selectedLabel ?? "" },
                                               set: { limitLabel = $0 })) {
                ForEach(labels, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 170)
            .disabled(labels.isEmpty)
            .help("Limit")
            Spacer(minLength: 8)
            Picker("Period", selection: $period) {
                Text("Day").tag(UsagePeriod.day)
                Text("Week").tag(UsagePeriod.week)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            Picker("View", selection: $showTable) {
                Image(systemName: "chart.bar").help("Chart").tag(false)
                Image(systemName: "tablecells").help("Table").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
    }

    private var windowSummary: some View {
        let now = Date()
        let done = windows.filter { !$0.inProgress(now: now) }
        let current = windows.last.flatMap { $0.inProgress(now: now) ? $0 : nil }
        let avg = done.isEmpty ? nil : done.reduce(0) { $0 + $1.peak } / done.count
        return HStack(spacing: 24) {
            stat("Weeks at the limit", done.isEmpty ? "–" : "\(done.filter(\.maxed).count) of \(done.count)")
            stat("Average peak", avg.map { "\($0)%" } ?? "–")
            if let current, let end = current.end {
                stat("This week, resets " + end.formatted(.dateTime.weekday(.abbreviated).hour().minute()),
                     current.maxed ? "Limit hit" : "\(current.peak)%")
            }
        }
    }

    private func windowColor(_ w: LimitWindow) -> Color { w.maxed ? .orange : .accentColor }

    private var windowChart: some View {
        let now = Date()
        return Chart {
            ForEach(windows.compactMap { w in span(w).map { (w, $0) } }, id: \.1.end) { w, s in
                BarMark(xStart: .value("From", s.start.addingTimeInterval(6 * 3600)),
                        xEnd: .value("To", s.end.addingTimeInterval(-6 * 3600)),
                        y: .value("Peak", min(w.peak, 100)))
                    .foregroundStyle(windowColor(w)
                        .opacity((w.inProgress(now: now) ? 0.55 : 1)
                                 * (hoveredWindow == nil || hoveredWindow == s.end ? 1 : 0.45)))
                    .cornerRadius(4)
                    .annotation(position: .top) {
                        Text(w.maxed ? "Hit" : "\(w.peak)%").font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
            }
            RuleMark(y: .value("Limit", 100))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .foregroundStyle(.secondary)
        }
        .chartYScale(domain: 0...110)
        .chartXScale(domain: range.from...max(range.to, windows.last?.end ?? range.to))
        .chartYAxis {
            AxisMarks(values: [0, 25, 50, 75, 100]) { v in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel { if let n = v.as(Int.self) { Text("\(n)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .weekOfYear, count: 2)) { _ in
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
                            hoveredWindow = proxy.value(atX: x, as: Date.self).flatMap { window(at: $0)?.end }
                        case .ended:
                            hoveredWindow = nil
                        }
                    }
                if let end = hoveredWindow, let w = window(at: end.addingTimeInterval(-1)),
                   let x = proxy.position(forX: end.addingTimeInterval(-Self.weekLength / 2)) {
                    windowTooltip(w)
                        .position(x: min(max(geo[proxy.plotAreaFrame].origin.x + x, 110),
                                         geo.size.width - 110),
                                  y: 30)
                }
            }
        }
        .frame(minHeight: 240)
    }

    private func windowTitle(_ w: LimitWindow) -> String {
        guard let s = span(w) else { return "Unknown window" }
        let f = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
        return s.start.formatted(f) + " – " + s.end.formatted(f)
    }

    private func outcome(_ w: LimitWindow) -> String {
        if let hit = w.maxedAt {
            var text = "Hit " + hit.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            if let end = w.end, end > hit {
                let left = Duration.seconds(end.timeIntervalSince(hit))
                text += ", " + left.formatted(.units(allowed: [.days, .hours], width: .narrow)) + " early"
            }
            return text
        }
        return w.inProgress(now: Date()) ? "Not yet" : "No"
    }

    private func windowTooltip(_ w: LimitWindow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(windowTitle(w)).font(.caption.weight(.semibold))
            Text("Peak \(w.peak)%" + (w.inProgress(now: Date()) ? " so far" : "")).font(.caption.monospacedDigit())
            Text("Limit hit: " + outcome(w)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
    }

    private var windowTable: some View {
        Table(windows.reversed(), selection: .constant(Set<Date>())) {
            TableColumn("Week") { w in Text(windowTitle(w)) }
            TableColumn("Peak") { w in Text("\(w.peak)%").monospacedDigit() }
            TableColumn("Limit hit") { w in Text(outcome(w)).foregroundStyle(w.maxed ? Color.orange : .primary) }
        }
        .frame(minHeight: 240)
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
