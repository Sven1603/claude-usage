import Foundation
import os
import ClaudeUsageCore

/// Records every account's limits over time and serves them to the history chart.
/// Only changes are written (see `shouldRecord`), to
/// ~/Library/Application Support/com.sven.claude-usage/history.jsonl.
@MainActor
final class UsageHistory: ObservableObject {
    static let shared = UsageHistory()

    /// All readings, with pre-0.9 readings matched to their org (see `resolveLegacyOrgs`).
    @Published private(set) var samples: [UsageSample]
    private var raw: [UsageSample]
    private var latest: [UsageSeriesKey: UsageSample]
    private let store: UsageHistoryStore
    private var loggedWriteError = false
    private static let log = Logger(subsystem: "com.sven.claude-usage", category: "history")

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("com.sven.claude-usage/history.jsonl")
    }

    private init() {
        store = UsageHistoryStore(fileURL: Self.fileURL)
        let loaded = store.loadAll()
        let resolved = resolveLegacyOrgs(loaded)
        raw = loaded
        samples = resolved
        latest = latestSamplePerSeries(resolved)
    }

    /// Called after every successful fetch of an account's limits.
    func record(accountId: String, orgUUID: String?, orgName: String?, limits: [UsageLimit], now: Date) {
        var fresh: [UsageSample] = []
        var seen = Set<UsageSeriesKey>()
        for l in limits {
            let sample = UsageSample(
                accountId: accountId, kind: l.kind, label: l.label, percent: l.percent,
                resetsAt: l.secondsToReset > 0 ? now.addingTimeInterval(TimeInterval(l.secondsToReset)) : nil,
                at: now, orgUUID: orgUUID, orgName: orgName)
            guard seen.insert(sample.seriesKey).inserted,
                  shouldRecord(previous: latest[sample.seriesKey], current: sample) else { continue }
            fresh.append(sample)
        }
        guard !fresh.isEmpty else { return }
        do {
            try store.append(fresh)
        } catch {
            // Keep the in-memory history going; log once so a full disk doesn't spam.
            if !loggedWriteError {
                loggedWriteError = true
                Self.log.error("history write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        for s in fresh { latest[s.seriesKey] = s }
        raw.append(contentsOf: fresh)
        samples = resolveLegacyOrgs(raw)
    }
}
