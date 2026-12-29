import Foundation
import Testing
@testable import NotifyKit

@Suite(.serialized)
struct DeliveryTests {
    @Test
    func testPropertiesEncodeAsNativeJSON() throws {
        let fields: [String: Notify.Property] = [
            "count": 2, "price": 4.99, "trial": true, "sources": ["store", "web"]
        ]
        let data = try JSONEncoder().encode(fields)
        let values = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(values["count"] as? Int == 2)
        #expect(values["price"] as? Double == 4.99)
        #expect(values["trial"] as? Bool == true)
        #expect(values["sources"] as? [String] == ["store", "web"])
    }

    @Test @MainActor
    func writeKeysUseNotifyWithoutAURL() {
        defer { Notify.configure("") }
        for length in [64, 96] {
            let key = "ntf_dev_" + String(repeating: "b", count: length)
            Notify.configure(key)
            guard let queue = Notify.eventQueue else {
                Issue.record("Expected hosted delivery")
                return
            }
            #expect(queue.delivery.baseURL.absoluteString == "https://notify-server-sh3y.onrender.com")
            #expect(queue.delivery.projectKey == key)
            Notify.configure(key, generateAnonymousUserID: false, trackStoreKit: false)
            guard let current = Notify.eventQueue else {
                Issue.record("Changing options stopped delivery")
                return
            }
            #expect(current === queue)
        }
    }

    @Test @MainActor
    func invalidKeysStopDelivery() async {
        defer { Notify.configure("") }
        for key in ["ntf_dev_invalid", ""] {
            Notify.configure("ntf_dev_" + String(repeating: "c", count: 96))
            #expect(Notify.eventQueue != nil)
            Notify.configure(key, trackActiveUsers: true, trackStoreKit: true)
            #expect(Notify.eventQueue == nil)
            #expect(Notify.presence == nil)
            #expect(Notify.storeMonitor == nil)
            await #expect(throws: Notify.DeliveryError.unconfigured) {
                _ = try await Notify.send("test")
            }
        }
    }

    @Test @MainActor
    func testRejectsMissingAndInsecureEndpoints() async {
        defer { Notify.configure("") }
        let cases: [(URL?, Notify.DeliveryError)] = [
            (nil, .unconfigured),
            (URL(string: "http://example.invalid"), .insecureEndpoint)
        ]
        for (url, expected) in cases {
            Notify.configure("test", baseURL: url)
            do {
                try await Notify.send("test")
                Issue.record("Expected delivery failure")
            } catch {
                #expect(error as? Notify.DeliveryError == expected)
            }
        }
    }
}
