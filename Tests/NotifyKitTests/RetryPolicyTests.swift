import Foundation
import Testing
@testable import NotifyKit

struct RetryPolicyTests {
    @Test func exponentialBackoffAndJitterAreBounded() {
        for (failures, floor, ceiling) in [(1, 1.0, 2.0), (2, 2, 3), (5, 16, 24),
                                          (9, 256, 316), (10, 300, 360), (Int.max, 300, 360)] {
            #expect(RetryPolicy.delay(failures: failures, retryAfter: nil, jitter: 0) == floor)
            #expect(RetryPolicy.delay(failures: failures, retryAfter: nil, jitter: 1) == ceiling)
        }
    }

    @Test func commonHintSpreadsRetriesAfterMinimum() {
        let delays = (0...1_000).map {
            RetryPolicy.delay(failures: 1, retryAfter: "60", jitter: Double($0) / 1_000)
        }
        #expect(delays.min() == 60)
        #expect(delays.max() == 90)
        #expect(Set(delays.map { Int($0) }).count == 31)
        #expect(RetryPolicy.delay(failures: 6, retryAfter: "2", jitter: 0) == 32)
        #expect(RetryPolicy.delay(failures: 1, retryAfter: " 172800 ", jitter: 0) == 172800)
    }

    @Test func dateAndMalformedHints() {
        let now = Date(timeIntervalSince1970: 0)
        let date = "Thu, 01 Jan 1970 00:01:00 GMT"
        #expect(RetryPolicy.delay(failures: 1, retryAfter: date, now: now, jitter: 0.5) == 75)
        for hint in ["", "0", "-20", "1.5", "NaN", "tomorrow", date] {
            #expect(RetryPolicy.delay(failures: 2, retryAfter: hint, now: now.addingTimeInterval(120), jitter: 0) == 2)
        }
    }
}
