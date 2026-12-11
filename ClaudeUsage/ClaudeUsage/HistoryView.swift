import SwiftUI
import Charts
import ClaudeUsageCore

/// How a limit's percent built up over time, per account: it climbs through each
/// window and drops to 0 at that account's own reset, so every window shows how
/// much of its limit was used. Accounts are identified by their claude.ai org, so
/// history survives signing out and back in; signed-out accounts stay listed.
struct HistoryView: View {
    @ObservedObject var history: UsageHistory
    @ObservedObject var model: UsageModel

    @State private var ownerId: String?
    @State private var limitLabel: String?
    @State private var span: Span = .month
    @State private var showTable = false
    @State private var hovered: Date?

    enum Span: Int, CaseIterable {
        case day = 1, week = 7, month = 28, quarter = 84
        var title: String {
            switch self {
            case .day: "1D"
            case .week: "1W"
            case .month: "4W"
            case .quarter: "12W"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            if windows.isEmpty {
                emptyState
            } else {
                summary
                if showTable { table } else { chart }
                Text("The line is the limit's percent: it builds up through each window and drops at the reset (dashed). Orange windows hit the limit.")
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

    private var series: [UsageSample] {
        guard let owner = selectedOwner, let label = selectedLabel else { return [] }
        let key = UsageSeriesKey(owner: owner, label: label)
        return history.samples.filter { $0.seriesKey == key }
    }

    private var length: TimeInterval { windowLength(kind: series.first?.kind ?? "weekly") }

    private var from: Date { Date().addingTimeInterval(-Double(span.rawValue) * 24 * 3600) }

    /// Windows that overlap the chosen span, oldest first.
    private var windows: [LimitWindow] {
        let from = from
        return limitWindows(series).filter { ($0.end ?? $0.lastReading) > from }
    }

    /// When a window starts: a full length before its reset, or its first reading.
    private func start(_ w: LimitWindow) -> Date { w.start(length: length) ?? w.firstReading }
    private func end(_ w: LimitWindow) -> Date { w.end ?? w.lastReading }

    private func window(at date: Date) -> LimitWindow? {
        windows.last { start($0) <= date && date < end($0) }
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
            Picker("Range", selection: $span) {
                ForEach(Span.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            .help("Time range")
            Picker("View", selection: $showTable) {
                Image(systemName: "chart.xyaxis.line").help("Chart").tag(false)
                Image(systemName: "tablecells").help("Table").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
    }

    private var summary: some View {
        let now = Date()
        let ended = windows.filter { !$0.inProgress(now: now) }
        let current = windows.last.flatMap { $0.inProgress(now: now) ? $0 : nil }
        return HStack(spacing: 24) {
            stat("Average used per window", averagePeak(windows, now: now).map { "\($0)%" } ?? "–",
                 help: ended.isEmpty ? "Shown once a window has reset" : "Peak of each ended window, averaged")
            stat("Windows at the limit", ended.isEmpty ? "–" : "\(ended.filter(\.maxed).count) of \(ended.count)")
            if let current, let reset = current.end {
                stat("This window, resets " + reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()),
                     current.maxed ? "Limit hit" : "\(current.peak)%")
            }
        }
    }

    private func stat(_ title: String, _ value: String, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit().weight(.semibold))
        }
        .help(help ?? "")
    }

    private func color(_ w: LimitWindow) -> Color { w.maxed ? .orange : .accentColor }

    /// One point of the drawn line, tagged with its window.
    private struct CurvePoint: Identifiable {
        let id: Int
        let window: Date
        let maxed: Bool
        let at: Date
        let percent: Int
    }

    private var curvePoints: [CurvePoint] {
        let ws = windows
        var out: [CurvePoint] = []
        for (w, curve) in zip(ws, usageCurveByWindow(ws, now: Date())) {
            for p in curve {
                out.append(CurvePoint(id: out.count, window: w.id, maxed: w.maxed, at: p.at, percent: p.percent))
            }
        }
        return out
    }

    @ChartContentBuilder
    private func curveMarks(_ points: [CurvePoint]) -> some ChartContent {
        ForEach(points) { p in
            AreaMark(x: .value("Time", p.at), yStart: .value("Base", 0), yEnd: .value("Used", p.percent),
                     series: .value("Window", p.window))
                .foregroundStyle((p.maxed ? Color.orange : Color.accentColor).opacity(0.18))
            LineMark(x: .value("Time", p.at), y: .value("Used", p.percent),
                     series: .value("Window", p.window))
                .foregroundStyle(p.maxed ? Color.orange : Color.accentColor)
                .lineStyle(StrokeStyle(lineWidth: 2))
        }
    }

    @ChartContentBuilder
    private func windowMarks(_ ws: [LimitWindow], upper: Date) -> some ChartContent {
        // Every reset: each window's end and (for the oldest shown) its start.
        ForEach(Array(Set(ws.compactMap { $0.end } + ws.compactMap { $0.start(length: length) }))
            .filter { $0 <= upper }, id: \.self) { reset in
            RuleMark(x: .value("Reset", reset))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .foregroundStyle(Color.secondary.opacity(0.6))
        }
        ForEach(ws) { w in
            let top = w.readings.max { $0.percent < $1.percent } ?? w.readings[0]
            PointMark(x: .value("Time", top.at), y: .value("Used", top.percent))
                .foregroundStyle(color(w))
                .symbolSize(24)
                .annotation(position: .top, spacing: 2) {
                    Text(w.maxed ? "Hit" : "\(w.peak)%")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(color(w))
                }
        }
    }

    private var chart: some View {
        let ws = windows
        let upper = max(Date(), ws.last?.end ?? Date())
        return Chart {
            curveMarks(curvePoints)
            windowMarks(ws, upper: upper)
            RuleMark(y: .value("Limit", 100))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .foregroundStyle(.secondary)
            if let h = hovered {
                RuleMark(x: .value("Hover", h)).foregroundStyle(Color.secondary.opacity(0.4))
            }
        }
        .chartXScale(domain: from...upper)
        .chartYScale(domain: 0...112)
        .chartPlotStyle { $0.clipped() }
        .chartYAxis {
            AxisMarks(values: [0, 25, 50, 75, 100]) { v in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel { if let n = v.as(Int.self) { Text("\(n)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel(format: span == .day
                               ? .dateTime.hour().minute()
                               : .dateTime.weekday(.abbreviated).day().month(.abbreviated))
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            hovered = proxy.value(atX: p.x - geo[proxy.plotAreaFrame].origin.x, as: Date.self)
                        case .ended:
                            hovered = nil
                        }
                    }
                if let h = hovered, let w = window(at: h), let x = proxy.position(forX: h) {
                    tooltip(w, at: h)
                        .position(x: min(max(geo[proxy.plotAreaFrame].origin.x + x, 110), geo.size.width - 110),
                                  y: 34)
                }
            }
        }
        .frame(minHeight: 240)
    }

    /// The percent at a moment: the last reading at or before it.
    private func percent(at date: Date, in w: LimitWindow) -> Int? {
        w.readings.last { $0.at <= date }?.percent
    }

    private func title(_ w: LimitWindow) -> String {
        let f: Date.FormatStyle = length < 24 * 3600
            ? .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()
            : .dateTime.weekday(.abbreviated).day().month(.abbreviated)
        let to = w.end.map { length < 24 * 3600 ? $0.formatted(.dateTime.hour().minute()) : $0.formatted(f) } ?? "?"
        return start(w).formatted(f) + " – " + to
    }

    private func outcome(_ w: LimitWindow) -> String {
        if let hit = w.maxedAt {
            var text = "Hit " + hit.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            if let end = w.end, end > hit {
                text += ", " + Duration.seconds(end.timeIntervalSince(hit))
                    .formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2))
                    + " early"
            }
            return text
        }
        return w.inProgress(now: Date()) ? "Not yet" : "No"
    }

    private func tooltip(_ w: LimitWindow, at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title(w)).font(.caption.weight(.semibold))
            if let p = percent(at: date, in: w) {
                Text(date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) + ": \(p)%")
                    .font(.caption.monospacedDigit())
            }
            Text("Peak \(w.peak)%" + (w.inProgress(now: Date()) ? " so far" : ""))
                .font(.caption.monospacedDigit())
            Text("Limit hit: " + outcome(w)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
    }

    private var table: some View {
        Table(windows.reversed(), selection: .constant(Set<Date>())) {
            TableColumn("Window") { w in Text(title(w)) }
            TableColumn("Used") { w in Text("\(w.peak)%").monospacedDigit() }
            TableColumn("Limit hit") { w in Text(outcome(w)).foregroundStyle(w.maxed ? Color.orange : .primary) }
        }
        .frame(minHeight: 240)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line").font(.largeTitle).foregroundStyle(.secondary)
            Text("No history yet").font(.headline)
            Text("Usage is recorded from now on while Claude Usage is running. Check back after a day of use.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
