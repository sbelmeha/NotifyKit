import Foundation
@testable import NotifyKit
import Testing

extension DeliveryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NOTIFY_TEST_ADMIN_TOKEN"]?.isEmpty == false,
                   "Requires a disposable local server"))
    @MainActor
    func testRoundTrip() async throws {
        let admin = try #require(ProcessInfo.processInfo.environment["NOTIFY_TEST_ADMIN_TOKEN"])
        let account = UUID().uuidString.lowercased()
        let server = TestServer()
        let login = try await server.request(
            "auth/dev", token: admin, body: ["account": account, "device_name": "NotifyKit tests"]
        )
        let session = try JSONDecoder().decode(TestServer.Session.self, from: login)

        do {
            let data = try await server.request(
                "projects", token: session.token, status: 201,
                body: ["name": account, "bundle_id": "test.\(account)"]
            )
            let project = try JSONDecoder().decode(TestServer.Project.self, from: data)
            Notify.configure(project.key, baseURL: server.baseURL)
            defer { Notify.configure("") }

            let ping = try EventDelivery(baseURL: server.baseURL, projectKey: project.key).heartbeat()
            for _ in 0..<2 {
                let (_, response) = try await URLSession.shared.data(for: ping)
                #expect((response as? HTTPURLResponse)?.statusCode == 204)
            }
            struct Snapshot: Decodable {
                struct Project: Decodable { let active_users: Int; let first_seen: [Int] }
                let window_seconds: Int
                let projects: [Project]
            }
            let snapshot = try await server.request("presence", token: session.token)
            let result = try JSONDecoder().decode(Snapshot.self, from: snapshot)
            #expect(result.window_seconds == 900)
            let counts = try #require(result.projects.first)
            #expect(counts.active_users == 1)
            #expect(counts.first_seen.count == 30)
            #expect(counts.first_seen.reduce(0, +) == 1)

            let id = try await Notify.send(
                "purchase", value: 49.99, unit: "USD", userID: "a",
                properties: ["isTrial": false, "product": "lifetime"]
            )
            try await Notify.send("duplicate", id: id)

            try await server.request("events", token: project.key, status: 401)
            let events = try await server.request("events", token: session.token)
            let records = try JSONDecoder().decode([TestServer.Event].self, from: events)
            #expect(records.count == 1)
            let event = try #require(records.first)
            #expect(event.id == id)
            #expect(event.project_id == project.id)
            #expect(event.name == "purchase")
            #expect(event.value == Decimal(string: "49.99"))
            #expect(event.user_id == "a")
            #expect(!event.properties.isTrial)

            let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
                for index in 0..<16 {
                    group.addTask {
                        try await Notify.send("purchase", value: Decimal(index), userID: "b",
                                              properties: ["isTrial": true])
                    }
                }
                var accepted: Set<UUID> = [id]
                for try await receipt in group { accepted.insert(receipt) }
                return accepted
            }
            let afterBurst = try await server.request("events", token: session.token)
            let saved = try JSONDecoder().decode([TestServer.Event].self, from: afterBurst)
            #expect(saved.count == 17)
            #expect(Set(saved.map(\.id)) == ids)

            struct Identity: Decodable {
                let name: String
                let user_id: String?
            }
            let first = try await Notify.send("anonymous")
            try await Notify.send("signed_in", userID: "member")
            try await Notify.send("again")
            Notify.configure(project.key, baseURL: server.baseURL, generateAnonymousUserID: false)
            try await Notify.send("disabled")
            try await Notify.send("explicit", userID: "member")
            Notify.configure(project.key, baseURL: server.baseURL)
            try await Notify.send("resumed")
            Notify.resetAnonymousUserID()
            try await Notify.send("reset")
            let history = try await server.request("events", token: session.token)
            let rows = try JSONDecoder().decode([Identity].self, from: history)
            func user(_ name: String) throws -> String? {
                guard let row = rows.first(where: { $0.name == name }) else { throw URLError(.badServerResponse) }
                return row.user_id
            }
            let anonymous = try #require(try user("anonymous"))
            #expect(UUID(uuidString: anonymous) != nil)
            #expect(try user("again") == anonymous)
            #expect(try user("signed_in") == "member")
            #expect(try user("disabled") == nil)
            #expect(try user("explicit") == "member")
            #expect(try user("resumed") == anonymous)
            let reset = try #require(try user("reset"))
            #expect(reset != anonymous)
            #expect(first != UUID(uuidString: anonymous))
            Notify.resetAnonymousUserID()

            try await server.request("projects/" + project.id.uuidString, token: session.token,
                                     status: 204, method: "DELETE")
            await #expect(throws: Notify.DeliveryError.rejected(401)) {
                try await Notify.send("after_deletion")
            }
        } catch {
            Issue.record(error)
        }

        try await server.request(
            "sessions/" + session.session_id.uuidString.lowercased(),
            token: session.token, status: 204, method: "DELETE"
        )
        try await server.request("events", token: session.token, status: 401)
    }
}

private struct TestServer {
    struct Session: Decodable { let token: String, session_id: UUID }
    struct Project: Decodable { let id: UUID, key: String }
    struct Event: Decodable {
        struct Properties: Decodable { let isTrial: Bool }
        let id, project_id: UUID
        let name, user_id: String
        let value: Decimal
        let properties: Properties
    }

    let baseURL = URL(string: "http://127.0.0.1:" + String(UInt16(ProcessInfo.processInfo.environment["NOTIFY_TEST_PORT"] ?? "") ?? 8080))!

    @discardableResult
    func request(_ path: String, token: String, status: Int = 200, method: String = "GET",
                 body: [String: String]? = nil) async throws -> Data {
        var request = URLRequest(url: baseURL.appending(path: "v1/" + path))
        request.httpMethod = body == nil ? method : "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == status)
        return data
    }
}
