import Foundation

/// One recorded reading of one limit for one account. Samples are only stored when
/// something changed (see `shouldRecord`), so history stays small.
public struct UsageSample: Codable, Equatable, Sendable {
    /// The app's local id for the signed-in account that took the reading.
    public let accountId: String
    public let kind: String
    /// Display label; also tells scoped weekly limits (Sonnet / Opus) apart.
    public let label: String
    public let percent: Int
    /// When the window this reading belongs to resets; nil when the API gave none.
    public let resetsAt: Date?
    public let at: Date
    /// The claude.ai organization the limits belong to. Stable across machines and
    /// re-sign-ins, so history follows it. nil in readings recorded before 0.9.
    public let orgUUID: String?
    /// The org's name when recorded, so history stays labelled after sign-out.
    public let orgName: String?

    public init(accountId: String, kind: String, label: String, percent: Int,
                resetsAt: Date?, at: Date, orgUUID: String? = nil, orgName: String? = nil) {
        self.accountId = accountId; self.kind = kind; self.label = label
        self.percent = percent; self.resetsAt = resetsAt; self.at = at
        self.orgUUID = orgUUID; self.orgName = orgName
    }

    /// Whose history this is: the org when known, else the local account.
    public var owner: String { orgUUID.map { "org:" + $0 } ?? "account:" + accountId }
    public var seriesKey: UsageSeriesKey { UsageSeriesKey(owner: owner, label: label) }

    func withOrg(_ uuid: String?, name: String?) -> UsageSample {
        UsageSample(accountId: accountId, kind: kind, label: label, percent: percent,
                    resetsAt: resetsAt, at: at, orgUUID: uuid, orgName: name)
    }
}

/// Identifies one line of history: one limit of one owner (see `UsageSample.owner`).
public struct UsageSeriesKey: Hashable, Sendable {
    public let owner: String
    public let label: String
    public init(owner: String, label: String) { self.owner = owner; self.label = label }
}

/// Readings recorded before history tracked orgs carry only the local account id.
/// Give each the org its account first reported afterwards (its org at upgrade
/// time), so old and new readings form one series. Unmatched ones stay as they are.
public func resolveLegacyOrgs(_ samples: [UsageSample]) -> [UsageSample] {
    var firstOrg: [String: (uuid: String, name: String?, at: Date)] = [:]
    for s in samples {
        guard let uuid = s.orgUUID else { continue }
        if let known = firstOrg[s.accountId], known.at <= s.at { continue }
        firstOrg[s.accountId] = (uuid, s.orgName, s.at)
    }
    return samples.map { s in
        guard s.orgUUID == nil, let org = firstOrg[s.accountId] else { return s }
        return s.withOrg(org.uuid, name: org.name)
    }
}

/// Someone with history: an org, or a local account that never reported one.
public struct HistoryOwner: Equatable, Identifiable, Sendable {
    public let id: String
    public let orgUUID: String?
    /// Latest recorded org name.
    public let orgName: String?
    /// Local account ids that recorded for it (on this machine).
    public let accountIds: Set<String>
}

/// Every owner that has history, in order of first appearance.
public func historyOwners(_ samples: [UsageSample]) -> [HistoryOwner] {
    var order: [String] = []
    var byId: [String: HistoryOwner] = [:]
    var nameAt: [String: Date] = [:]
    for s in samples {
        let id = s.owner
        let prev = byId[id]
        if prev == nil { order.append(id) }
        var name = prev?.orgName
        if let n = s.orgName, s.at >= (nameAt[id] ?? .distantPast) { name = n; nameAt[id] = s.at }
        byId[id] = HistoryOwner(id: id, orgUUID: s.orgUUID, orgName: name,
                                accountIds: (prev?.accountIds ?? []).union([s.accountId]))
    }
    return order.compactMap { byId[$0] }
}

/// A reset time that moves forward by more than this is a new window. Smaller
/// shifts are jitter: `resetsAt` is rebuilt from a seconds-to-reset countdown.
let newWindowShift: TimeInterval = 30 * 60

/// Whether `current` belongs to a different limit window than `previous`.
public func isNewWindow(previous: UsageSample, current: UsageSample) -> Bool {
    if let prevReset = previous.resetsAt, current.at >= prevReset { return true }
    if let prevReset = previous.resetsAt, let curReset = current.resetsAt {
        return curReset.timeIntervalSince(prevReset) > newWindowShift
    }
    // No reset info on one side: a drop in percent can only be a reset.
    return current.percent < previous.percent
}

/// Store a reading only when the percent changed or a new window started.
public func shouldRecord(previous: UsageSample?, current: UsageSample) -> Bool {
    guard let previous else { return true }
    return current.percent != previous.percent || isNewWindow(previous: previous, current: current)
}

public enum UsagePeriod: String, CaseIterable, Sendable {
    case day, week
}

/// Usage in one day or week.
public struct UsageBucket: Equatable, Sendable {
    public let start: Date
    /// Percentage points of the limit consumed in this period, summed across
    /// resets: 150 means one and a half full windows.
    public let used: Int
    /// Highest percent reached in this period; nil when there were no readings.
    public let peak: Int?
}

/// Turn the samples of ONE series into contiguous day/week buckets covering
/// `from`...`to`. A rise counts as usage; after a reset the new window's percent
/// counts from zero; a drop inside a window counts as nothing. The first sample
/// ever is only a baseline: what came before it is unknown.
public func aggregateUsage(_ samples: [UsageSample], period: UsagePeriod, calendar: Calendar,
                           from: Date, to: Date) -> [UsageBucket] {
    let component: Calendar.Component = period == .day ? .day : .weekOfYear
    guard let first = calendar.dateInterval(of: component, for: from)?.start, from <= to else { return [] }

    var starts: [Date] = []
    var cursor = first
    while cursor <= to {
        starts.append(cursor)
        guard let next = calendar.date(byAdding: component, value: 1, to: cursor) else { break }
        cursor = next
    }
    var used = Array(repeating: 0, count: starts.count)
    var peak = [Int?](repeating: nil, count: starts.count)

    var previous: UsageSample?
    for sample in samples.sorted(by: { $0.at < $1.at }) {
        defer { previous = sample }
        guard sample.at >= first, sample.at <= to,
              let start = calendar.dateInterval(of: component, for: sample.at)?.start,
              let i = starts.firstIndex(of: start) else { continue }
        let delta: Int
        if let previous {
            delta = isNewWindow(previous: previous, current: sample)
                ? sample.percent : max(0, sample.percent - previous.percent)
        } else {
            delta = 0
        }
        used[i] += delta
        peak[i] = max(peak[i] ?? 0, sample.percent)
    }
    return starts.indices.map { UsageBucket(start: starts[$0], used: used[$0], peak: peak[$0]) }
}

/// Last sample of every series, so recording can resume after a relaunch.
public func latestSamplePerSeries(_ samples: [UsageSample]) -> [UsageSeriesKey: UsageSample] {
    var latest: [UsageSeriesKey: UsageSample] = [:]
    for s in samples where latest[s.seriesKey].map({ $0.at <= s.at }) ?? true {
        latest[s.seriesKey] = s
    }
    return latest
}

/// Append-only JSON Lines file of samples. Unreadable lines are skipped, so a
/// write cut off by a crash costs one reading, not the history.
public struct UsageHistoryStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = .sortedKeys; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d
    }()

    public func append(_ samples: [UsageSample]) throws {
        guard !samples.isEmpty else { return }
        var data = Data()
        for s in samples {
            data.append(try Self.encoder.encode(s))
            data.append(0x0A)
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            // Start on a fresh line if the last write was cut off mid-line.
            try handle.seek(toOffset: end - 1)
            if handle.readData(ofLength: 1) != Data([0x0A]) { data.insert(0x0A, at: 0) }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: data)
    }

    public func loadAll() -> [UsageSample] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return data.split(separator: 0x0A).compactMap {
            try? Self.decoder.decode(UsageSample.self, from: Data($0))
        }
    }
}
