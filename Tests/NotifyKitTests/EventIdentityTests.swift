import Foundation
import Testing
@testable import NotifyKit

extension DeliveryTests {
    @MainActor @Test func anonymousIdentityScopeAndReset() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = URL(string: "https://a.example")!
        let delivery = EventDelivery(baseURL: url, projectKey: "one")
        let id = try delivery.anonymousUserID(defaults: defaults)
        #expect(UUID(uuidString: id) != nil)
        let reopened = try #require(UserDefaults(suiteName: suite))
        let fresh = EventDelivery(baseURL: url, projectKey: "one")
        #expect(try fresh.anonymousUserID(defaults: reopened) == id)
        let other = EventDelivery(baseURL: url, projectKey: "two")
        let otherID = try other.anonymousUserID(defaults: defaults)
        #expect(otherID != id)
        let host = EventDelivery(baseURL: URL(string: "https://b.example")!, projectKey: "one")
        #expect(try host.anonymousUserID(defaults: defaults) != id)
        let live = delivery.installationID(defaults: defaults)
        #expect(live.uuidString != id)
        delivery.forgetAnonymousUserID(defaults: defaults)
        #expect(try fresh.anonymousUserID(defaults: reopened) != id)
        #expect(try other.anonymousUserID(defaults: defaults) == otherID)
        #expect(delivery.installationID(defaults: defaults) == live)
    }
}

extension DeliveryTests {
    @MainActor @Test func rotationPreservesTimelineWithoutSharingQueues() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = URL(string: "https://a.example")!
        let project = UUID()
        func delivery(_ id: UUID, _ digit: String) -> EventDelivery {
            let scope = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            return EventDelivery(baseURL: url, projectKey: "ntf_dev_" + scope + String(repeating: digit, count: 64))
        }
        let legacy = EventDelivery(baseURL: url, projectKey: "ntf_dev_" + String(repeating: "a", count: 64))
        let saved = try legacy.anonymousUserID(defaults: defaults)
        legacy.rememberProject(project, defaults: defaults)
        let first = delivery(project, "b")
        let next = delivery(project, "c")
        #expect(try first.anonymousUserID(defaults: defaults) == saved)
        #expect(try next.anonymousUserID(defaults: defaults) == saved)
        #expect(try delivery(UUID(), "b").anonymousUserID(defaults: defaults) != saved)
        #expect(first.storageScope != next.storageScope)
        #expect(first.installationID(defaults: defaults) != next.installationID(defaults: defaults))
        next.forgetAnonymousUserID(defaults: defaults)
        let reset = try first.anonymousUserID(defaults: defaults)
        #expect(reset != saved)
        #expect(try legacy.anonymousUserID(defaults: defaults) == reset)
        #expect(try next.anonymousUserID(defaults: defaults) == reset)
    }
}
