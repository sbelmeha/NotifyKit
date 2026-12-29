import Foundation

enum RetryPolicy {
    static let maxFailures = 10

    // Spread even the first retry across a full second. A common server hint
    // is a lower bound, so randomize after applying it.
    static func delay(failures: Int, retryAfter: String?, now: Date = .now,
                      jitter: Double = .random(in: 0...1)) -> TimeInterval {
        let exponent = min(maxFailures, max(1, failures)) - 1
        let backoff = min(300, Double(1 << exponent))
        let minimum = max(backoff, serverDelay(retryAfter, now: now))
        let window = min(60, max(1, minimum / 2))
        return minimum + window * jitter
    }

    static func serverDelay(_ header: String?, now: Date = .now) -> TimeInterval {
        guard let value = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return 0 }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = UInt64(value) {
            return min(Double(seconds), Date.distantFuture.timeIntervalSince(now))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value) else { return 0 }
        return max(0, date.timeIntervalSince(now))
    }
}
