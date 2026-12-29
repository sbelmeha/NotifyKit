import Foundation
import Testing
@testable import NotifyKit

struct HTTPPolicyTests {
    @Test(arguments: [
        "https://user:secret@example.invalid", "https://example.invalid?token=value",
        "https://example.invalid#fragment", "http://example.invalid", "https:/missing-host"
    ])
    func rejectsAmbiguousOrigins(_ value: String) throws {
        let delivery = EventDelivery(baseURL: try #require(URL(string: value)), projectKey: "test")
        #expect(throws: Notify.DeliveryError.insecureEndpoint) { try delivery.validateEndpoint() }
        #expect(throws: Notify.DeliveryError.insecureEndpoint) { try delivery.heartbeat() }
    }

    @Test func notifyServiceAcceptsRequests() throws {
        let delivery = EventDelivery(baseURL: EventDelivery.notifyURL, projectKey: "test")
        try delivery.validateEndpoint()
    }

    #if !DEBUG
    @Test func releaseRejectsLoopback() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:8080"))
        let delivery = EventDelivery(baseURL: url, projectKey: "test")
        #expect(throws: Notify.DeliveryError.insecureEndpoint) { try delivery.validateEndpoint() }
        await #expect(throws: Notify.DeliveryError.insecureEndpoint) {
            _ = try await EventDelivery.upload(URLRequest(url: url))
        }
    }
    #endif

    @Test(arguments: ["https://example.invalid/v1/events", "https://notify-server-sh3y.onrender.com:444/v1/presence",
                      "https://notify-server-sh3y.onrender.com.example.invalid/v1/events"])
    func transportRejectsOtherDestinations(_ address: String) async throws {
        let request = URLRequest(url: try #require(URL(string: address)))
        await #expect(throws: Notify.DeliveryError.insecureEndpoint) {
            _ = try await EventDelivery.upload(request)
        }
    }

    @Test func noRedirectsOrSharedAppCredentials() async throws {
        let session = EventDelivery.session
        #expect(!session.configuration.httpShouldSetCookies)
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.urlCredentialStorage == nil)
        #expect(session.configuration.urlCache == nil)
        let delegate = try #require(session.delegate as? EventDelivery.RedirectPolicy)
        let origin = try #require(URL(string: "https://example.invalid/v1/events"))
        let task = session.dataTask(with: origin)
        defer { task.cancel() }
        for code in [301, 302, 303, 307, 308] {
            let response = try #require(HTTPURLResponse(url: origin, statusCode: code, httpVersion: nil, headerFields: nil))
            let destination = try #require(URL(string: "https://other.invalid/"))
            let next: URLRequest? = await withCheckedContinuation { result in
                delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                    newRequest: URLRequest(url: destination)) { result.resume(returning: $0) }
            }
            #expect(next == nil)
        }
    }
}
