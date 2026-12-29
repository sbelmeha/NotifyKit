import Foundation
import Testing
@testable import NotifyKit

private func purchase(_ index: Int) -> EventPayload {
    let id = UUID(uuidString: String(format: "12345678-1234-4234-8234-%012d", index))!
    return EventPayload(id: id, timestamp: .now, name: "purchase", title: nil, description: nil,
                        icon: nil, value: 4.99, unit: "USD", userID: nil, properties: nil)
}

// NotifyServer starts two independent test processes that share only a temporary queue.
struct ReliabilityTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NOTIFY_RELIABILITY_PHASE"] != nil,
                   "Run NotifyServer's offline reliability fixture"))
    func persistedDelivery() async throws {
        let env = ProcessInfo.processInfo.environment
        let port = try #require(env["NOTIFY_TEST_PORT"].flatMap(UInt16.init))
        let url = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let root = URL(filePath: try #require(env["NOTIFY_QUEUE_ROOT"]), directoryHint: .isDirectory)
        let delivery = EventDelivery(baseURL: url, projectKey: try #require(env["NOTIFY_BUSY_KEY"]))
        switch env["NOTIFY_RELIABILITY_PHASE"] {
        case "fill":
            try await fillQueue(delivery, root)
        case "resume":
            let quiet = EventDelivery(baseURL: url, projectKey: try #require(env["NOTIFY_QUIET_KEY"]))
            try await recover(delivery, root)
            try await competingDevices(delivery, quiet, root)
        default:
            Issue.record("Unknown phase")
        }
    }

    private func fillQueue(_ delivery: EventDelivery, _ root: URL) async throws {
        let queue = EventQueue(delivery: delivery, root: root)
        let refused = try await withThrowingTaskGroup(of: Int?.self) { group in
            for index in 0...200 {
                group.addTask {
                    do {
                        _ = try await queue.send(purchase(index))
                        Issue.record("Received an unexpected confirmation")
                    } catch Notify.DeliveryError.throttled(let delay) {
                        #expect(delay > 0)
                    } catch Notify.DeliveryError.queueFull {
                        return index
                    }
                    return nil
                }
            }
            var full = [Int]()
            for try await index in group {
                if let index { full.append(index) }
            }
            return full
        }
        await queue.stop()
        try #require(refused.count == 1)
        var store = EventStore(root: root, delivery: delivery)
        let saved = try store.restore()
        let expected = Set((0...200).map { purchase($0).id }).subtracting([purchase(refused[0]).id])
        #expect(saved.count == 200)
        #expect(Set(saved.map { $0.1.id }) == expected)
        let retry = try #require(try store.retryState())
        #expect(retry.deadline > .now)
        #expect(retry.failures == 3)
        try Data(String(refused[0]).utf8).write(to: root.appending(path: "refused"))
    }

    private func recover(_ delivery: EventDelivery, _ root: URL) async throws {
        var store = EventStore(root: root, delivery: delivery)
        let saved = try store.restore()
        try #require(saved.count == 200)
        let retry = try #require(try store.retryState())
        #expect(retry.failures == 3)
        let deadline = retry.deadline
        let first = try delivery.request(for: saved.prefix(50).map { $0.1 })
        let transport = LostReceipt()
        let queue = EventQueue(delivery: delivery, root: root) { request in
            #expect(Date.now >= deadline)
            return try await transport.upload(request)
        }
        try await queue.resume()
        try await waitForDrain([store.directory])
        await queue.stop()
        let attempts = await transport.bodies
        try #require(attempts.count >= 5)
        #expect(attempts[0] == first.httpBody)
        #expect(attempts[0] == attempts[1])
        #expect(try store.retryState() == nil)
        // Capacity must be reusable once the full queue has drained.
        let refused = try String(contentsOf: root.appending(path: "refused"), encoding: .utf8)
        let payload = purchase(try #require(Int(refused)))
        let next = EventQueue(delivery: delivery, root: root)
        let receipt = try await next.send(payload)
        #expect(receipt == payload.id)
        await next.stop()
    }

    private func competingDevices(_ busy: EventDelivery, _ quiet: EventDelivery, _ root: URL) async throws {
        var queues = [EventQueue]()
        var directories = [URL]()
        for device in 0..<10 {
            let folder = root.appending(path: "phone-\(device)")
            var store = EventStore(root: folder, delivery: busy)
            for index in 0..<50 {
                _ = try store.append(EncodedEvent(purchase(201 + device * 50 + index)))
            }
            directories.append(store.directory)
            queues.append(EventQueue(delivery: busy, root: folder))
        }
        for queue in queues { try await queue.resume() }
        try await Task.sleep(for: .milliseconds(300))
        let independent = EventQueue(delivery: quiet, root: root)
        let id = try await independent.send(purchase(701))
        #expect(id == purchase(701).id)
        await independent.stop()
        try await waitForDrain(directories)
        for queue in queues { await queue.stop() }
    }

    private func waitForDrain(_ directories: [URL]) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while ContinuousClock.now < deadline {
            let pending = try directories.contains { folder in
                try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasSuffix(".event") }
            }
            if !pending { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Timed out waiting for persisted deliveries")
    }
}

private actor LostReceipt {
    var bodies = [Data]()

    func upload(_ request: URLRequest) async throws -> (Data, URLResponse) {
        bodies.append(try #require(request.httpBody))
        let result = try await URLSession.shared.data(for: request)
        if bodies.count == 1 {
            // The real API committed this batch, but its receipt never reached the SDK.
            try #require((result.1 as? HTTPURLResponse)?.statusCode == 200)
            throw URLError(.networkConnectionLost)
        }
        return result
    }
}
