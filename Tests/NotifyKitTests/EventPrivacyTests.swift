import Foundation
import Testing
@testable import NotifyKit

struct EventPrivacyTests {
    @Test func credentialsNeverReachDiskOrTransport() async throws {
        let base = try #require(URL(string: "https://example.invalid"))
        let delivery = EventDelivery(baseURL: base, projectKey: "ntf_dev_" + String(repeating: "c", count: 64))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = EventQueue(delivery: delivery, root: root) { _ in
            Issue.record("Unsafe event reached delivery")
            throw URLError(.cancelled)
        }
        let token = "ntf_session_" + String(repeating: "b", count: 64)
        func event(_ name: String = "test", title: String? = nil, properties: [String: Notify.Property]? = nil) -> EventPayload {
            EventPayload(id: UUID(), timestamp: .now, name: name, title: title, description: nil,
                         icon: nil, value: nil, unit: nil, userID: nil, properties: properties)
        }
        for payload in [event(delivery.projectKey), event(title: "copied " + token),
                        event(properties: ["Access_Token": "bad"]), event(properties: ["clientSecret": "bad"]),
                        event(properties: ["text": [[.string(delivery.projectKey)]]]),
                        event(properties: ["header": "Bearer abcdefghijklmnopqrstuvwxyz"])] {
            await #expect(throws: Notify.DeliveryError.rejected(400)) { try await queue.send(payload) }
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        var store = EventStore(root: root, delivery: delivery)
        _ = try store.append(EncodedEvent(event("password_reset", properties: ["token_count": 2])))
        let attrs = try FileManager.default.attributesOfItem(atPath: store.directory.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        await queue.stop()
    }

    @Test func forgettingOneInstallationPreservesOthers() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let url = try #require(URL(string: "https://example.invalid"))
        let one = EventDelivery(baseURL: url, projectKey: "one")
        let two = EventDelivery(baseURL: url, projectKey: "two")
        let old = one.installationID(defaults: defaults)
        let other = two.installationID(defaults: defaults)
        one.forgetInstallation(defaults: defaults)
        #expect(one.installationID(defaults: defaults) != old)
        #expect(two.installationID(defaults: defaults) == other)
    }
}
