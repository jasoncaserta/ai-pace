import Foundation

struct UsageRateLimit: LocalizedError {
    let retryAt: Date?

    var errorDescription: String? {
        guard let retryAt else { return "Rate limited. Usage may be stale." }
        return "Rate limited. Retry after \(retryAt.formatted(date: .omitted, time: .shortened))."
    }

    static func retryDate(_ value: String?, now: Date = .now) -> Date? {
        guard let value else { return nil }
        if let seconds = Double(value) {
            return seconds.isFinite && seconds > 0 ? now.addingTimeInterval(seconds) : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), date > now else { return nil }
        return date
    }

    // The CLIs can report a status code, a message, or both. A reference to the
    // rate limits endpoint alone (e.g. a malformed response) isn't throttling.
    static func fromCLI(_ message: String, now: Date = .now) -> Self? {
        if let json = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any] {
            return fromError(json["error"] as? [String: Any] ?? json, now: now)
        }
        return parse(message, now: now)
    }

    static func fromError(_ error: [String: Any], now: Date = .now) -> Self? {
        let data = error["data"] as? [String: Any] ?? [:]
        let fields = [error, data]
        let status = fields.contains { integerValue($0["code"]) == 429 || integerValue($0["status"]) == 429 }
        let message = [error["message"], error["status"], error["code"], error["error"]]
            .compactMap { $0 as? String }.joined(separator: " ")
        let delay = fields.compactMap { integerValue($0["retryAfterSeconds"] ?? $0["retry_after"] ?? $0["retryAfter"]) }.first
        return parse(message, status429: status, delay: delay, now: now)
    }

    private static func parse(_ message: String, status429: Bool = false, delay: Int? = nil, now: Date) -> Self? {
        let text = message.lowercased()
        guard status429 || text.contains(/\b(429|too many requests|rate[ _-]?limit(ed|[ _-]exceeded|[ _-]reached)|resource_exhausted)\b/) else {
            return nil
        }
        let hint = text.firstMatch(of: /retry[ _-](?:after|in)["' :\t=]+([0-9]+)\s*(minutes?|mins?|m|seconds?|secs?|s)?\b/)
        let seconds = delay.map(Double.init) ?? hint.flatMap { match in
            Double(match.1).map { $0 * (match.2?.first == "m" ? 60 : 1) }
        }
        return Self(retryAt: seconds.flatMap { $0.isFinite && $0 > 0 ? now.addingTimeInterval($0) : nil })
    }
}

extension ProviderSnapshot {
    static func failure(_ provider: ProviderKind, error: Error, warning: String? = nil) -> Self {
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit: UsageRateLimit?
        if case ProcessRunnerError.rateLimited(let value) = error {
            limit = value
        } else if let value = error as? UsageRateLimit {
            limit = value
        } else if provider == .claude {
            limit = nil
        } else {
            limit = UsageRateLimit.fromCLI(description)
        }
        let message = limit == nil ? description : "Rate limited"
        return Self(
            provider: provider,
            fiveHour: .placeholder(.fiveHour, message: message),
            weekly: .placeholder(.weekly, message: message),
            detail: nil,
            warning: limit.map { [warning, $0.localizedDescription].compactMap { $0 }.joined(separator: " ") } ?? warning,
            isRateLimited: limit != nil,
            retryAt: limit?.retryAt
        )
    }
}
