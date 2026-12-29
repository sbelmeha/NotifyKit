import Foundation

struct EncodedEvent: Sendable {
    let id: UUID
    let body: Data

    init(_ event: EventPayload) throws {
        try event.validate()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        id = event.id
        body = try encoder.encode(event)
        guard body.count <= 64 * 1024 else { throw Notify.DeliveryError.rejected(413) }
    }

    init(restoring bytes: Data) throws {
        guard bytes.count <= 64 * 1024 else { throw Notify.DeliveryError.rejected(413) }
        struct Header: Decodable { let id: UUID }
        id = try JSONDecoder().decode(Header.self, from: bytes).id
        body = bytes
    }
}

struct EventDelivery: Sendable {
    static let notifyURL = URL(string: "https://notify-server-sh3y.onrender.com")!

    let baseURL: URL
    let projectKey: String

    // Don't inherit the host app's cookies, cached responses or saved credentials.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
    }()

    private static func isTestFixture(_ url: URL) -> Bool {
        #if DEBUG
        url.scheme == "http" && url.host == "127.0.0.1"
        #else
        false
        #endif
    }

    // Check the destination again at the network boundary, including for heartbeats.
    static func upload(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw Notify.DeliveryError.insecureEndpoint }
        let hosted = url.scheme == notifyURL.scheme && url.host == notifyURL.host && url.port == notifyURL.port
        guard hosted || isTestFixture(url), url.user == nil, url.password == nil else {
            throw Notify.DeliveryError.insecureEndpoint
        }
        return try await session.data(for: request)
    }

    final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            // Even a redirect that strips Authorization can forward the event body.
            completionHandler(nil)
        }
    }

    func validateEndpoint() throws {
        guard let host = baseURL.host, !host.isEmpty, baseURL.user == nil, baseURL.password == nil,
              baseURL.query == nil, baseURL.fragment == nil else {
            throw Notify.DeliveryError.insecureEndpoint
        }
        guard baseURL.scheme == "https" || Self.isTestFixture(baseURL) else {
            throw Notify.DeliveryError.insecureEndpoint
        }
    }

    func request(for events: [EncodedEvent]) throws -> URLRequest {
        try validateEndpoint()
        let path = events.count == 1 ? "v1/events" : "v1/events/batch"
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer " + projectKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if events.count == 1 {
            request.httpBody = events[0].body
        } else {
            // Join already encoded JSON objects without rounding decimals or re-encoding keys.
            var body = Data(#"{"events":["#.utf8)
            for (index, event) in events.enumerated() {
                if index > 0 { body.append(0x2C) }
                body.append(event.body)
            }
            body.append(contentsOf: "]}".utf8)
            request.httpBody = body
        }
        return request
    }

    func verify(_ data: Data, status: Int, expected: [UUID]) throws {
        struct Receipt: Decodable { let id: UUID }
        struct BatchReceipt: Decodable { let ids: [UUID] }

        guard status == 200 || status == 201 else { throw Notify.DeliveryError.rejected(status) }
        let decoder = JSONDecoder()
        let ids = expected.count == 1
            ? [try decoder.decode(Receipt.self, from: data).id]
            : try decoder.decode(BatchReceipt.self, from: data).ids
        guard ids == expected else { throw Notify.DeliveryError.unexpectedResponse }
    }
}

extension HTTPURLResponse {
    var rejectsProjectKey: Bool {
        statusCode == 401 && value(forHTTPHeaderField: "Notify-Project-Key") == "invalid"
    }
}
