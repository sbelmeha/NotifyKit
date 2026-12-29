import Foundation
import Testing
@testable import NotifyKit

struct EventDeliveryTests {
    private let delivery = EventDelivery(baseURL: URL(string: "https://example.org/api")!, projectKey: "sample")

    @Test func preservesEventIdentityAndCustomKeys() throws {
        let event = EventPayload(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 0),
            name: "purchase", title: nil, description: nil, icon: nil,
            value: Decimal(string: "4.99"), unit: "USD", userID: "user",
            properties: ["isTrial": false]
        )
        let request = try delivery.request(for: [EncodedEvent(event)])
        #expect(request.url?.path == "/api/v1/events")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sample")
        let data = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["id"] as? String == event.id.uuidString)
        #expect(payload["timestamp"] as? String == "1970-01-01T00:00:00Z")
        #expect(payload["user_id"] as? String == "user")
        #expect(payload["value"] as? Double == 4.99)
        #expect(payload["title"] == nil)
        #expect(payload["properties"] as? [String: Bool] == ["isTrial": false])
    }

    @Test(arguments: [200, 201])
    func checksReceiptIdentity(status: Int) throws {
        let id = UUID()
        let receipt = try JSONEncoder().encode(["id": id])
        try delivery.verify(receipt, status: status, expected: [id])
        #expect(throws: Notify.DeliveryError.unexpectedResponse) {
            try delivery.verify(receipt, status: status, expected: [UUID()])
        }
    }
}
