import Foundation

/// One account's weekly usage. A nil snapshot means this check did not read it.
public struct AccountReading: Sendable {
    public let account: String
    public let snapshot: UsageSnapshot?
    public init(account: String, snapshot: UsageSnapshot?) {
        self.account = account; self.snapshot = snapshot
    }
}

/// `~/.oda-local/accounts.tsv`, shared with other writers. QuotaBar owns only the lines it signed.
public enum AccountsFile {
    static let owner = "QuotaBar"
    static let header = "account\tweek_used\tfable_week_used\tresets_utc\tread_utc\twritten_by"

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".oda-local/accounts.tsv")
    }

    public static func merge(_ existing: String, _ readings: [AccountReading]) -> String {
        var top = header
        var foreign: [String] = []
        var owned: [String: String] = [:]
        var lines = existing.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if let first = lines.first, first.hasPrefix("account\t") { top = first; lines.removeFirst() }
        for line in lines {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            if fields.count == 6, fields[5].trimmingCharacters(in: .whitespacesAndNewlines) == owner {
                owned[String(fields[0])] = line
            } else {
                foreign.append(line)
            }
        }
        let ours = readings.map { reading in
            let account = clean(reading.account)
            if let snapshot = reading.snapshot { return line(account, snapshot) }
            return owned[account] ?? [account, "unknown", "unknown", "unknown", "never", owner].joined(separator: "\t")
        }
        return ([top] + foreign + ours).joined(separator: "\n") + "\n"
    }

    /// True when every account already has a QuotaBar line read within `maxAge` seconds,
    /// so that many callers in a row do not each ask the provider again.
    public static func isFresh(_ existing: String, accounts: [String], now: Date, maxAge: TimeInterval) -> Bool {
        var read: [String: Date] = [:]
        for line in existing.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6, fields[5] == owner,
                  let date = ISO8601DateFormatter().date(from: fields[4].replacingOccurrences(of: "Z", with: ":00Z")) else { continue }
            read[fields[0]] = date
        }
        return !accounts.isEmpty && accounts.allSatisfy { account in
            read[clean(account)].map { now.timeIntervalSince($0) < maxAge } ?? false
        }
    }

    public static func write(_ readings: [AccountReading], to url: URL) throws {
        var existing = ""
        // A file that exists but cannot be read is left alone rather than overwritten.
        if FileManager.default.fileExists(atPath: url.path) { existing = try String(contentsOf: url, encoding: .utf8) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try merge(existing, readings).write(to: url, atomically: true, encoding: .utf8)
    }

    private static func clean(_ label: String) -> String {
        label.components(separatedBy: .controlCharacters).joined(separator: " ")
    }

    private static func line(_ account: String, _ snapshot: UsageSnapshot) -> String {
        let week = snapshot.windows.first { $0.title == UsageWindow.claudeWeeklyTitle }
        let fable = snapshot.windows.first { $0.title.hasPrefix("Fable") && $0.title.hasSuffix(" weekly") }
        return [account, percent(week?.usedPercent), percent(fable?.usedPercent),
                minute(week?.resetsAt), minute(snapshot.fetchedAt), owner].joined(separator: "\t")
    }

    private static func percent(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))%" } ?? "unknown"
    }

    private static func minute(_ date: Date?) -> String {
        guard let date else { return "unknown" }
        // Reset times arrive a fraction short of the minute, so round rather than truncate.
        let rounded = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
        return rounded.formatted(.iso8601).replacingOccurrences(of: ":00Z", with: "Z")
    }
}
