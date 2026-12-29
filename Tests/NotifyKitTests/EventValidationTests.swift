import Foundation
import Testing
@testable import NotifyKit

struct EventValidationTests {
    private func payload(extra: String = "", properties: [String: Notify.Property]? = nil) -> EventPayload {
        func text(_ field: String, _ count: Int) -> String {
            String(repeating: "🙂", count: count) + (field == extra ? "x" : "")
        }
        return EventPayload(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            name: String(repeating: "a", count: extra == "name" ? 101 : 100),
            title: text("title", 200), description: text("description", 2_000),
            icon: text("icon", 64), value: 1.25, unit: text("unit", 32),
            userID: text("userID", 256), properties: properties
        )
    }

    @Test func textLimitsCountUnicodeScalars() throws {
        _ = try EncodedEvent(payload())
        for field in ["name", "title", "description", "icon", "unit", "userID"] {
            #expect(throws: Notify.DeliveryError.rejected(400)) {
                try EncodedEvent(payload(extra: field))
            }
        }
    }

    @Test func propertyLimits() throws {
        let key = String(repeating: "🙂", count: 100)
        let text = String(repeating: "🙂", count: 1_000)
        var properties = Dictionary(uniqueKeysWithValues: (0..<49).map { (String($0), Notify.Property.bool(true)) })
        properties[key] = [[.string(text)]]
        _ = try EncodedEvent(payload(properties: properties))
        properties["extra"] = true
        let list = Array(repeating: Notify.Property.bool(true), count: 50)
        _ = try EncodedEvent(payload(properties: ["list": .array(list)]))
        let invalid: [[String: Notify.Property]] = [
            properties, [key + "x": true], [key: [.string(text + "x")]],
            [key: [[[]]]], [key: .array(list + [true])], [key: "a\0b"],
            ["\0": false], [key: .number(.nan)]
        ]
        for fields in invalid {
            #expect(throws: Notify.DeliveryError.rejected(400)) {
                try EncodedEvent(payload(properties: fields))
            }
        }
    }

    @Test func encodedByteLimit() throws {
        // Measure the envelope first so every individual field stays valid.
        func encode(_ bytes: Int) throws -> Data {
            let parts = stride(from: 0, to: bytes, by: 4_000).map { offset in
                Notify.Property.string(String(repeating: "🙂", count: min(4_000, bytes - offset) / 4))
            }
            return try EncodedEvent(payload(properties: [
                "list": .array(parts), "tail": .string(String(repeating: "x", count: bytes % 4))
            ])).body
        }
        let limit = 64 * 1_024
        let sample = 54_000
        let capacity = limit - (try encode(sample).count - sample)
        #expect(try encode(capacity).count == limit)
        #expect(throws: Notify.DeliveryError.rejected(413)) { try encode(capacity + 1) }
    }
}
