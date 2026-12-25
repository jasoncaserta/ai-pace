import Foundation

// T3 refreshes the provider health timestamp even when the usage request fails.
struct T3ClaudeUsage: Decodable {
    struct Auth: Decodable {
        let status: String
        let email: String?
        let workspaceId: String?
    }

    struct Limits: Decodable {
        struct Window: Decodable {
            let id: String
            let usedPercent: Double
            let resetsAt: String?
            let windowDurationMins: Double?
        }

        let checkedAt: String
        let windows: [Window]
    }

    let enabled: Bool
    let checkedAt: String
    let auth: Auth
    let usageLimits: Limits?

    static let cacheURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/caches/claudeAgent.json")
}

// Claude reports current usage with each reply. T3 logs it, and unlike the usage endpoint it isn't rate limited.
struct T3LiveClaudeUsage {
    struct Window: Decodable {
        let utilization: Double
        let resetsAt: Double
    }

    private struct Line: Decodable {
        struct Event: Decodable {
            struct Payload: Decodable {
                struct Info: Decodable { let unifiedWindows: [String: Window]? }
                let info: Info
                enum CodingKeys: String, CodingKey { case info = "rate_limit_info" }
            }
            let payload: Payload
        }
        let event: Event
    }

    let date: Date
    let windows: [String: Window]

    static let logsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata/logs/provider")

    static func latest(in directory: URL, now: Date) -> T3LiveClaudeUsage? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let recent = files.compactMap { url -> (URL, Date)? in
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) < 5 * 3600 else { return nil }
            return (url, modified)
        }
        .sorted { $0.1 > $1.1 }
        var newest: T3LiveClaudeUsage?
        for (url, modified) in recent.prefix(40) {
            // The remaining files were last written before this reading.
            if let newest, newest.date > modified { break }
            if let found = last(in: url, now: now), found.date > newest?.date ?? .distantPast { newest = found }
        }
        return newest
    }

    private static func last(in url: URL, now: Date) -> T3LiveClaudeUsage? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        try? file.seek(toOffset: size > 2_000_000 ? size - 2_000_000 : 0)
        guard let data = try? file.readToEnd() else { return nil }

        // Quotes inside conversation text are escaped, so this matches only real events.
        let marker = Data(#""payload":{"type":"rate_limit_event""#.utf8)
        var end = data.endIndex
        while let match = data.range(of: marker, options: .backwards, in: data.startIndex..<end) {
            end = match.lowerBound
            let start = data[..<match.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? data.startIndex
            let stop = data[match.upperBound...].firstIndex(of: 10) ?? data.endIndex
            let line = data[start..<stop]
            guard line.first == UInt8(ascii: "["), let bracket = line.firstIndex(of: UInt8(ascii: "]")),
                  let brace = line.firstIndex(of: UInt8(ascii: "{")),
                  let date = try? Date(String(decoding: line[(start + 1)..<bracket], as: UTF8.self),
                                       strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                  date <= now,
                  let parsed = try? JSONDecoder().decode(Line.self, from: line[brace...]),
                  let windows = parsed.event.payload.info.unifiedWindows, !windows.isEmpty else { continue }
            return T3LiveClaudeUsage(date: date, windows: windows)
        }
        return nil
    }
}

// T3 leaves out the account while its check uses the long-lived token, such as around login renewal.
actor T3AccountMatch {
    private var account: [String] = []
    private var date = Date.distantPast

    func record(_ account: [String], at date: Date) {
        self.account = account
        self.date = date
    }

    func isRecent(for account: [String], now: Date) -> Bool {
        account == self.account && now.timeIntervalSince(date) < 1200
    }
}

extension ClaudeProbe {
    func sharedUsage(for account: ClaudeAccountInfo?, now: Date = .now) async -> ProviderSnapshot? {
        guard let email = account?.email, !email.isEmpty,
              let workspace = account?.organizationID, !workspace.isEmpty,
              let data = try? Data(contentsOf: t3CacheURL),
              let cache = try? JSONDecoder().decode(T3ClaudeUsage.self, from: data),
              cache.enabled, cache.auth.status == "authenticated",
              cache.auth.email.map({ $0.caseInsensitiveCompare(email) == .orderedSame }) ?? true,
              cache.auth.workspaceId.map({ $0 == workspace }) ?? true else { return nil }

        let identified = cache.auth.email != nil && cache.auth.workspaceId != nil
        var t3IsChecking = parseISODate(cache.checkedAt).map { (0...1200).contains(now.timeIntervalSince($0)) } ?? false
        if t3IsChecking {
            if identified {
                await t3Match.record([email, workspace], at: now)
            } else {
                t3IsChecking = await t3Match.isRecent(for: [email, workspace], now: now)
            }
        }

        func window(_ kind: UsageWindowKind, used: Double?, reset: String?, minutes: Double? = nil) -> UsageWindow {
            let resetsAt = parseISODate(reset)
            // An unused window has no reset time.
            guard let used, (0...100).contains(used), reset == nil || resetsAt != nil else {
                return .placeholder(kind, message: "—")
            }
            return UsageWindow(kind: kind, usedPercentage: used, resetsAt: resetsAt,
                               duration: minutes.flatMap { $0 > 0 ? $0 * 60 : nil })
        }
        func cliWindow(_ kind: UsageWindowKind, id: String) -> UsageWindow {
            let item = account?.usage?.windows[id]
            return window(kind, used: item?.usedPercent, reset: item?.resetsAt)
        }
        func t3Window(_ kind: UsageWindowKind, id: String) -> UsageWindow {
            let item = identified ? cache.usageLimits?.windows.first { $0.id == id } : nil
            return window(kind, used: item?.usedPercent, reset: item?.resetsAt, minutes: item?.windowDurationMins)
        }

        // T3 stamps the time it asked, but the Claude CLI can answer with a reading up to an hour old.
        let cliDate = account?.usage?.date
        let t3Date = parseISODate(cache.usageLimits?.checkedAt)
        var five = t3Window(.fiveHour, id: "five_hour")
        var week = t3Window(.weekly, id: "seven_day")
        var timestamp = t3Date.map { min($0, cliDate ?? $0) }
        let cliWeek = cliWindow(.weekly, id: "seven_day")
        let knownReset = [week.resetsAt, cliWeek.resetsAt].compactMap { $0 }.max()
        if let cliDate, cliDate > t3Date ?? .distantPast || (five.usedPercentage == nil && week.usedPercentage == nil) {
            five = cliWindow(.fiveHour, id: "five_hour")
            week = cliWeek
            timestamp = cliDate
        }
        // Usage stays flat between replies, so a live reading ages more slowly than a polled one.
        var maxAge: TimeInterval = 600

        if let live = T3LiveClaudeUsage.latest(in: t3LogsURL, now: now), live.date > timestamp ?? .distantPast,
           Self.isSameAccount(live, knownReset: knownReset, now: now) {
            func liveWindow(_ kind: UsageWindowKind, id: String) -> UsageWindow {
                guard let item = live.windows[id], (0...1).contains(item.utilization) else {
                    return .placeholder(kind, message: "—")
                }
                return UsageWindow(kind: kind, usedPercentage: item.utilization * 100,
                                   resetsAt: Date(timeIntervalSince1970: item.resetsAt))
            }
            five = liveWindow(.fiveHour, id: "five_hour")
            week = liveWindow(.weekly, id: "seven_day")
            timestamp = live.date
            maxAge = 3600
            // T3 can pause its checks while threads keep running, such as when the Mac is locked.
            if now.timeIntervalSince(live.date) < 1200 { t3IsChecking = true }
        }
        guard t3IsChecking else { return nil }

        let hasUsage = five.usedPercentage != nil || week.usedPercentage != nil
        let delayed = !hasUsage || now.timeIntervalSince(timestamp ?? .distantPast) > maxAge
            || [five, week].contains { ($0.resetsAt ?? .distantFuture) <= now }
        return ProviderSnapshot(provider: .claude, fiveHour: five, weekly: week, detail: "T3 Code",
                                warning: delayed ? ProviderSnapshot.waitingForT3Warning : nil,
                                sharedUsageAt: hasUsage ? timestamp : nil, waitingForT3: delayed)
    }

    // Live readings don't name an account, and sessions can use another token, so match the weekly reset.
    private static func isSameAccount(_ live: T3LiveClaudeUsage, knownReset: Date?, now: Date) -> Bool {
        guard let knownReset, let reset = live.windows["seven_day"]?.resetsAt else { return false }
        let difference = reset - knownReset.timeIntervalSince1970
        if knownReset > now { return abs(difference) < 60 }
        // Later weeks reset at the same time of the week.
        return difference > -60 && abs(difference.remainder(dividingBy: 7 * 86400)) < 60
    }
}
