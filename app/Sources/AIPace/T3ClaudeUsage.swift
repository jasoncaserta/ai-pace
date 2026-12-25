import Foundation

// T3 refreshes the provider health timestamp even when the usage request fails.
struct T3ClaudeUsage: Decodable {
    struct Auth: Decodable {
        let status: String
        let email: String
        let workspaceId: String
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
        return files.compactMap { url -> (URL, Date)? in
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) < 5 * 3600 else { return nil }
            return (url, modified)
        }
        .sorted { $0.1 > $1.1 }
        .prefix(12)
        .compactMap { last(in: $0.0, now: now) }
        .max { $0.date < $1.date }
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

extension ClaudeProbe {
    func sharedUsage(for account: ClaudeAccountInfo?, now: Date = .now) -> ProviderSnapshot? {
        guard let email = account?.email, !email.isEmpty,
              let workspace = account?.organizationID, !workspace.isEmpty,
              let data = try? Data(contentsOf: t3CacheURL),
              let cache = try? JSONDecoder().decode(T3ClaudeUsage.self, from: data),
              cache.enabled, cache.auth.status == "authenticated",
              cache.auth.email.caseInsensitiveCompare(email) == .orderedSame,
              cache.auth.workspaceId == workspace,
              let check = parseISODate(cache.checkedAt),
              (0...1200).contains(now.timeIntervalSince(check)) else { return nil }

        let limits = cache.usageLimits
        // T3 stamps the time it asked, but the Claude CLI can answer with a reading up to an hour old.
        let cachedAt = parseISODate(limits?.checkedAt).map { min($0, account?.usageFetchedAt ?? $0) }
        func cachedWindow(_ kind: UsageWindowKind, id: String) -> UsageWindow {
            guard let cachedAt, cachedAt <= now,
                  let item = limits?.windows.first(where: { $0.id == id }),
                  (0...100).contains(item.usedPercent),
                  let reset = parseISODate(item.resetsAt) else {
                return .placeholder(kind, message: "—")
            }
            return UsageWindow(kind: kind, usedPercentage: item.usedPercent, resetsAt: reset,
                               duration: item.windowDurationMins.flatMap { $0 > 0 ? $0 * 60 : nil })
        }
        var five = cachedWindow(.fiveHour, id: "five_hour")
        var week = cachedWindow(.weekly, id: "seven_day")
        var timestamp = cachedAt
        // Usage stays flat between replies, so a live reading ages more slowly than a polled one.
        var maxAge: TimeInterval = 600

        if let live = T3LiveClaudeUsage.latest(in: t3LogsURL, now: now), live.date > cachedAt ?? .distantPast,
           Self.sameWeek(live, week, now: now) {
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
        }
        let hasUsage = five.usedPercentage != nil || week.usedPercentage != nil
        let delayed = !hasUsage || now.timeIntervalSince(timestamp ?? .distantPast) > maxAge
            || [five, week].contains { ($0.resetsAt ?? .distantFuture) <= now }
        return ProviderSnapshot(provider: .claude, fiveHour: five, weekly: week, detail: "T3 Code",
                                warning: delayed ? "Waiting for T3 Code." : nil,
                                sharedUsageAt: hasUsage ? timestamp : nil, waitingForT3: delayed)
    }

    // Sessions can use a different token, so a different weekly reset means a different account.
    private static func sameWeek(_ live: T3LiveClaudeUsage, _ week: UsageWindow, now: Date) -> Bool {
        guard let known = week.resetsAt, known > now, let reset = live.windows["seven_day"]?.resetsAt else { return true }
        return abs(known.timeIntervalSince1970 - reset) < 60
    }
}
