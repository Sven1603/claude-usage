import XCTest
@testable import ClaudeUsageCore

final class UsageHistoryTests: XCTestCase {
    // Fixed UTC calendar so day boundaries don't depend on the test machine.
    private var cal: Calendar = {
        var c = Calendar(identifier: .iso8601)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let day0 = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01 00:00 UTC (Thursday)

    private func t(_ hours: Double) -> Date { day0.addingTimeInterval(hours * 3600) }
    private func s(_ at: Double, _ pct: Int, resetsAt: Double? = nil,
                   account: String = "a", label: String = "5-hour session") -> UsageSample {
        UsageSample(accountId: account, kind: "session", label: label, percent: pct,
                    resetsAt: resetsAt.map(t), at: t(at))
    }

    // MARK: shouldRecord

    func test_recordsFirstSample() {
        XCTAssertTrue(shouldRecord(previous: nil, current: s(0, 10, resetsAt: 5)))
    }

    func test_skipsUnchangedPercentSameWindow() {
        // resetsAt jitters by a second between polls; that is not a new window.
        XCTAssertFalse(shouldRecord(previous: s(0, 10, resetsAt: 5),
                                    current: s(0.01, 10, resetsAt: 5.0003)))
    }

    func test_recordsPercentChange() {
        XCTAssertTrue(shouldRecord(previous: s(0, 10, resetsAt: 5), current: s(1, 11, resetsAt: 5)))
    }

    func test_recordsNewWindowEvenAtSamePercent() {
        XCTAssertTrue(shouldRecord(previous: s(0, 0, resetsAt: 5), current: s(6, 0, resetsAt: 11)))
    }

    // MARK: isNewWindow

    func test_newWindowWhenResetMovesForward() {
        XCTAssertTrue(isNewWindow(previous: s(0, 50, resetsAt: 5), current: s(6, 10, resetsAt: 11)))
    }

    func test_newWindowWhenPreviousResetHasPassed() {
        // Mac slept across the reset; current has no reset time yet (unused window).
        XCTAssertTrue(isNewWindow(previous: s(0, 50, resetsAt: 5), current: s(6, 0)))
    }

    func test_dropWithoutResetInfoIsNewWindow() {
        XCTAssertTrue(isNewWindow(previous: s(0, 50), current: s(1, 5)))
    }

    func test_dropWithinSameWindowIsNotNewWindow() {
        // A correction by the API inside the same window must not count as fresh usage.
        XCTAssertFalse(isNewWindow(previous: s(0, 50, resetsAt: 5), current: s(1, 45, resetsAt: 5)))
    }

    func test_resetTimeJitterIsNotNewWindow() {
        // Seen in real data: the API's reset time jumped 32 min later for one poll
        // while usage kept climbing. That must not restart the window.
        XCTAssertFalse(isNewWindow(previous: s(0, 63, resetsAt: 50),
                                   current: s(0.5, 64, resetsAt: 50.54)))
        XCTAssertFalse(shouldRecord(previous: s(0, 64, resetsAt: 50),
                                    current: s(0.5, 64, resetsAt: 50.54)))
    }

    func test_earlyResetIsNewWindow() {
        // Reset moved a day ahead and percent dropped, before the old reset time.
        XCTAssertTrue(isNewWindow(previous: s(0, 70, resetsAt: 50), current: s(1, 3, resetsAt: 74)))
    }

    // MARK: limitWindows

    private func w(_ at: Double, _ pct: Int, resetsAt: Double) -> UsageSample {
        s(at, pct, resetsAt: resetsAt, label: "Weekly (all)")
    }

    func test_windowsSplitAtResetAndReportPeakAndHit() {
        let samples = [w(0, 40, resetsAt: 100), w(50, 99, resetsAt: 100), w(60, 100, resetsAt: 100),
                       w(80, 100, resetsAt: 100),
                       w(110, 5, resetsAt: 268), w(120, 30, resetsAt: 268)]
        let ws = limitWindows(samples)
        XCTAssertEqual(ws.count, 2)
        XCTAssertEqual(ws.map(\.peak), [100, 30])
        XCTAssertEqual(ws.map(\.maxedAt), [t(60), nil])
        XCTAssertEqual(ws.map(\.end), [t(100), t(268)])
        XCTAssertEqual(ws[1].start(length: 168 * 3600), t(100))
        XCTAssertTrue(ws[1].inProgress(now: t(130)))
        XCTAssertFalse(ws[0].inProgress(now: t(130)))
    }

    func test_windowEndIgnoresOneJitteredReading() {
        let samples = [w(0, 60, resetsAt: 100), w(1, 61, resetsAt: 100.54), w(2, 62, resetsAt: 100)]
        let ws = limitWindows(samples)
        XCTAssertEqual(ws.count, 1)
        XCTAssertEqual(ws[0].end, t(100))
        XCTAssertNil(ws[0].maxedAt)
    }

    // MARK: aggregateUsage

    func test_sumsIncreasesWithinOneDay() {
        let samples = [s(1, 10, resetsAt: 5), s(2, 30, resetsAt: 5), s(3, 45, resetsAt: 5)]
        let b = aggregateUsage(samples, period: .day, calendar: cal, from: t(0), to: t(23))
        XCTAssertEqual(b.map(\.used), [35])          // first sample is the baseline
        XCTAssertEqual(b.map(\.peak), [45])
        XCTAssertEqual(b.first?.start, day0)
    }

    func test_countsAcrossResetsWithoutGoingNegative() {
        // Window 1 reaches 80%, resets, window 2 reaches 40%.
        let samples = [s(1, 0, resetsAt: 5), s(4, 80, resetsAt: 5),
                       s(6, 10, resetsAt: 11), s(8, 40, resetsAt: 11)]
        let b = aggregateUsage(samples, period: .day, calendar: cal, from: t(0), to: t(23))
        XCTAssertEqual(b.map(\.used), [120])         // 80 + 10 + 30
        XCTAssertEqual(b.map(\.peak), [80])
    }

    func test_splitsAcrossDaysAndFillsEmptyDays() {
        let samples = [s(20, 0, resetsAt: 25), s(22, 30, resetsAt: 25),   // day 1: +30
                       s(26, 20, resetsAt: 30),                           // day 2: new window +20
                       s(72, 5, resetsAt: 77)]                            // day 4: new window +5
        let b = aggregateUsage(samples, period: .day, calendar: cal, from: t(0), to: t(80))
        XCTAssertEqual(b.map(\.used), [30, 20, 0, 5])
        XCTAssertEqual(b.map(\.peak), [30, 20, nil, 5])
        XCTAssertEqual(b.map(\.start), [t(0), t(24), t(48), t(72)])
    }

    func test_weeksStartOnMonday() {
        // day0 is Thursday Jan 1; its ISO week starts Monday Dec 29 2025.
        let samples = [s(1, 0, resetsAt: 5), s(2, 10, resetsAt: 5),
                       s(5 * 24, 20, resetsAt: 125)]                      // Tue Jan 6: next week
        let b = aggregateUsage(samples, period: .week, calendar: cal, from: t(0), to: t(5 * 24))
        XCTAssertEqual(b.map(\.used), [10, 20])
        XCTAssertEqual(b.first?.start, t(-3 * 24))
    }

    func test_ignoresSamplesOutsideRangeButUsesThemAsBaseline() {
        let samples = [s(-2, 40, resetsAt: 2), s(1, 50, resetsAt: 2)]
        let b = aggregateUsage(samples, period: .day, calendar: cal, from: t(0), to: t(23))
        XCTAssertEqual(b.map(\.used), [10])
    }

    func test_unsortedInputIsSorted() {
        let samples = [s(3, 45, resetsAt: 5), s(1, 10, resetsAt: 5)]
        let b = aggregateUsage(samples, period: .day, calendar: cal, from: t(0), to: t(23))
        XCTAssertEqual(b.map(\.used), [35])
    }

    // MARK: store

    func test_storeRoundTripsAndAppends() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.jsonl")
        let store = UsageHistoryStore(fileURL: url)
        try store.append([s(1, 10, resetsAt: 5)])
        try store.append([s(2, 20, resetsAt: 5), s(2, 3, label: "Weekly (all)")])
        let loaded = UsageHistoryStore(fileURL: url).loadAll()
        XCTAssertEqual(loaded.count, 3)
        XCTAssertEqual(loaded[1].percent, 20)
        XCTAssertEqual(loaded[1].resetsAt, t(5))
        XCTAssertNil(loaded[2].resetsAt)
    }

    func test_storeSkipsCorruptLines() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.jsonl")
        let store = UsageHistoryStore(fileURL: url)
        try store.append([s(1, 10)])
        let h = try FileHandle(forWritingTo: url); h.seekToEndOfFile()
        h.write(Data("{not json\n".utf8)); try h.close()       // e.g. a half-written line
        try store.append([s(2, 20)])
        XCTAssertEqual(store.loadAll().map(\.percent), [10, 20])
    }

    func test_missingFileLoadsEmpty() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jsonl")
        XCTAssertEqual(UsageHistoryStore(fileURL: url).loadAll(), [])
    }

    func test_latestPerSeries() {
        let latest = latestSamplePerSeries([s(1, 10), s(2, 20), s(1, 5, label: "Weekly (all)"),
                                            s(3, 1, account: "b")])
        XCTAssertEqual(latest[UsageSeriesKey(owner: "account:a", label: "5-hour session")]?.percent, 20)
        XCTAssertEqual(latest[UsageSeriesKey(owner: "account:a", label: "Weekly (all)")]?.percent, 5)
        XCTAssertEqual(latest.count, 3)
    }

    // MARK: org identity

    private func o(_ at: Double, _ pct: Int, account: String, org: String?, name: String? = nil,
                   label: String = "Weekly (all)") -> UsageSample {
        UsageSample(accountId: account, kind: "weekly_all", label: label, percent: pct,
                    resetsAt: nil, at: t(at), orgUUID: org, orgName: name)
    }

    func test_seriesKeyUsesOrgWhenKnown() {
        // Two local accounts (or two machines) signed in to the same org share a series.
        XCTAssertEqual(o(1, 5, account: "a", org: "O1").seriesKey,
                       o(1, 5, account: "b", org: "O1").seriesKey)
        XCTAssertEqual(o(1, 5, account: "a", org: nil).seriesKey.owner, "account:a")
        XCTAssertEqual(o(1, 5, account: "a", org: "O1").seriesKey.owner, "org:O1")
    }

    func test_legacySamplesTakeTheOrgTheirAccountLaterReported() {
        let samples = [o(1, 5, account: "a", org: nil), o(2, 6, account: "b", org: nil),
                       o(3, 7, account: "a", org: "O1", name: "Acme"),
                       o(4, 8, account: "a", org: "O2", name: "Later org")]
        let resolved = resolveLegacyOrgs(samples)
        XCTAssertEqual(resolved.map(\.orgUUID), ["O1", nil, "O1", "O2"])
        XCTAssertEqual(resolved[0].orgName, "Acme")
        XCTAssertEqual(resolved[0].percent, 5)                  // only identity is filled in
    }

    func test_oldJsonLinesWithoutOrgStillDecode() throws {
        let line = #"{"accountId":"a","at":1767225600,"kind":"session","label":"5-hour session","percent":3}"#
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        let sample = try d.decode(UsageSample.self, from: Data(line.utf8))
        XCTAssertNil(sample.orgUUID)
        XCTAssertEqual(sample.percent, 3)
    }

    func test_ownersListsEveryOrgEverSeenWithLatestName() {
        let owners = historyOwners([o(1, 5, account: "a", org: "O1", name: "Old name"),
                                    o(2, 6, account: "b", org: "O2", name: "Beta"),
                                    o(3, 7, account: "c", org: "O1", name: "New name"),
                                    o(4, 1, account: "d", org: nil)])
        XCTAssertEqual(owners.map(\.id), ["org:O1", "org:O2", "account:d"])
        XCTAssertEqual(owners[0].orgName, "New name")
        XCTAssertEqual(owners[0].accountIds, ["a", "c"])
        XCTAssertEqual(owners[0].orgUUID, "O1")
        XCTAssertNil(owners[2].orgUUID)
    }
}
