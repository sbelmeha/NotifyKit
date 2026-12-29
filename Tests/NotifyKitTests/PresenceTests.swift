import Foundation
import Testing
@testable import NotifyKit

extension DeliveryTests {
    @Test func appVersionHeader() {
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        for invalid in [nil, "", "1.2 beta", "2..1", "12345678901"] {
            request.includeAppVersion(invalid)
            #expect(request.value(forHTTPHeaderField: "Notify-App-Version") == nil)
        }
        request.includeAppVersion("2.10.1")
        #expect(request.value(forHTTPHeaderField: "Notify-App-Version") == "2.10.1")
    }

    @MainActor @Test func optInAndReconfiguration() throws {
        defer { Notify.configure("") }
        let url = URL(string: "https://example.invalid")!
        Notify.configure("one", baseURL: url)
        #expect(Notify.presence == nil)
        Notify.configure("one", baseURL: url, trackActiveUsers: true)
        let tracker = try #require(Notify.presence)
        tracker.start()
        tracker.start()
        #expect(tracker.task != nil)
        tracker.pause()
        #expect(tracker.task == nil)
        Notify.configure("one", baseURL: url, trackActiveUsers: true)
        #expect(Notify.presence === tracker)
        tracker.start()
        Notify.configure("one", baseURL: url)
        #expect(Notify.presence == nil)
        #expect(tracker.task == nil)
        Notify.configure("invalid", trackActiveUsers: true)
        #expect(Notify.presence == nil)
        Notify.configure("one", baseURL: URL(string: "http://example.invalid"), trackActiveUsers: true)
        #expect(Notify.presence == nil)
    }

    @Test func heartbeatIdentity() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func identity(_ key: String, _ host: String) throws -> UUID {
            let base = try #require(URL(string: "https://" + host))
            let request = try EventDelivery(baseURL: base, projectKey: key).heartbeat(defaults: defaults)
            #expect(request.url?.path == "/v1/presence")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + key)
            let body = try JSONDecoder().decode([String: UUID].self, from: #require(request.httpBody))
            #expect(body.count == 1)
            return try #require(body["installation_id"])
        }
        let first = try identity("one", "a.example")
        #expect(try identity("one", "a.example") == first)
        #expect(try identity("two", "a.example") != first)
        #expect(try identity("one", "b.example") != first)
    }

    @Test func firstSeenSurvivesFailureAndStopsAfterReceipt() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try #require(URL(string: "https://example.invalid"))
        let delivery = EventDelivery(baseURL: url, projectKey: "a")
        let header = "Notify-First-Seen"
        var first = try delivery.heartbeat(defaults: defaults)
        #expect(first.value(forHTTPHeaderField: header) == "1")
        for code in [429, 503, 204] {
            let response = try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
            delivery.acknowledgePresence(response, request: &first, defaults: defaults)
            let next = try delivery.heartbeat(defaults: defaults)
            #expect(next.httpBody == first.httpBody)
            #expect(next.value(forHTTPHeaderField: header) == (code == 204 ? nil : "1"))
            #expect(first.value(forHTTPHeaderField: header) == next.value(forHTTPHeaderField: header))
        }
        let other = try EventDelivery(baseURL: url, projectKey: "b").heartbeat(defaults: defaults)
        #expect(other.value(forHTTPHeaderField: header) == "1")
    }
}
