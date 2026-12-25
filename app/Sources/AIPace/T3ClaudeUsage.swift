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
        let timestamp = parseISODate(limits?.checkedAt)
        func window(_ kind: UsageWindowKind, id: String) -> UsageWindow {
            guard let timestamp, timestamp <= now,
                  let item = limits?.windows.first(where: { $0.id == id }),
                  (0...100).contains(item.usedPercent),
                  let reset = parseISODate(item.resetsAt) else {
                return .placeholder(kind, message: "—")
            }
            return UsageWindow(kind: kind, usedPercentage: item.usedPercent, resetsAt: reset,
                               duration: item.windowDurationMins.flatMap { $0 > 0 ? $0 * 60 : nil })
        }
        let five = window(.fiveHour, id: "five_hour")
        let week = window(.weekly, id: "seven_day")
        let hasUsage = five.usedPercentage != nil || week.usedPercentage != nil
        let delayed = !hasUsage || now.timeIntervalSince(timestamp ?? .distantPast) > 600
            || [five, week].contains { ($0.resetsAt ?? .distantFuture) <= now }
        return ProviderSnapshot(provider: .claude, fiveHour: five, weekly: week, detail: "T3 Code",
                                warning: delayed ? "Waiting for T3 Code." : nil,
                                sharedUsageAt: hasUsage ? timestamp : nil, waitingForT3: delayed)
    }
}
