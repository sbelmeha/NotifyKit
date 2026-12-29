import Foundation
import Testing
@testable import NotifyKit

final class EventQueueTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)

    deinit { try? FileManager.default.removeItem(at: root) }

    private let delivery = EventDelivery(baseURL: URL(string: "https://example.org")!, projectKey: "test")

    private func event(name: String = "signup", title: String? = nil, timestamp: Date = .now,
                       properties: [String: Notify.Property]? = nil) -> EventPayload {
        EventPayload(id: UUID(), timestamp: timestamp, name: name, title: title, description: nil,
                     icon: nil, value: nil, unit: nil, userID: nil, properties: properties)
    }

    private func largeEvent() -> EventPayload {
        let text = Notify.Property.string(String(repeating: "🙂", count: 320))
        return event(properties: Dictionary(uniqueKeysWithValues: (0..<50).map { (String($0), text) }))
    }

    @Test func restoresIdenticalEventWithoutAnotherSend() async throws {
        let payload = event(title: "Offline")
        let queue = EventQueue(delivery: delivery, root: root) { _ in
            throw URLError(.notConnectedToInternet)
        }
        await #expect(throws: Notify.DeliveryError.queued(id: payload.id)) {
            try await queue.send(payload)
        }
        await queue.stop()

        var store = EventStore(root: root, delivery: delivery)
        let records = try store.restore()
        try #require(records.count == 1)
        #expect(records[0].1.id == payload.id)
        #expect(!store.directory.lastPathComponent.contains(delivery.projectKey))
        #expect(!String(decoding: records[0].1.body, as: UTF8.self).contains(delivery.projectKey))
        let transport = Recorder()
        let relaunched = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        try await relaunched.resume()
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: records[0].0.path) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        await relaunched.stop()
        #expect(await transport.bodies == [records[0].1.body])
        #expect(try store.restore().isEmpty)
    }

    @Test func restoresCooldownAndScopesEventsToDestination() async throws {
        let transport = Recorder(statuses: [429], retryAfter: 60)
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        do {
            _ = try await queue.send(event())
            Issue.record("Expected throttling")
        } catch Notify.DeliveryError.throttled { }
        await queue.stop()
        for other in [EventDelivery(baseURL: delivery.baseURL, projectKey: "another"),
                      EventDelivery(baseURL: URL(string: "https://other.example.org")!, projectKey: "test")] {
            var separate = EventStore(root: root, delivery: other)
            #expect(try separate.restore().isEmpty)
        }
        let relaunched = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        try await relaunched.resume()
        let second = event()
        await #expect(throws: Notify.DeliveryError.queued(id: second.id)) {
            try await relaunched.send(second)
        }
        await relaunched.stop()
        var store = EventStore(root: root, delivery: delivery)
        #expect(try store.restore().count == 2)
        #expect(try store.retryState()?.deadline.timeIntervalSinceNow ?? 0 > 30)
        #expect(await transport.sizes == [1])
    }

    @Test(arguments: [400, 401, 403, 404, 409, 413, 422])
    func rejectedEventDoesNotReplay(status: Int) async throws {
        let transport = Recorder(statuses: [status])
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        await #expect(throws: Notify.DeliveryError.rejected(status)) {
            try await queue.send(event())
        }
        await queue.stop()
        #expect(await transport.sizes == [1])
        var store = EventStore(root: root, delivery: delivery)
        #expect(try store.restore().isEmpty)
    }

    @Test(arguments: [408, 425, 429, 500, 502, 503, 504])
    func temporaryErrorsKeepExactEvent(status: Int) async throws {
        let transport = Recorder(statuses: [status], retryAfter: 60)
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        let payload = event()
        do {
            _ = try await queue.send(payload)
            Issue.record("Missing delivery error")
        } catch let error as Notify.DeliveryError {
            if status == 429 || status == 503 {
                guard case .throttled(let delay) = error else {
                    Issue.record("Expected throttling")
                    return
                }
                #expect((60...90).contains(delay))
            } else {
                #expect(error == .queued(id: payload.id))
            }
        }
        await queue.stop()
        var store = EventStore(root: root, delivery: delivery)
        let saved = try store.restore()
        let state = try #require(try store.retryState())
        #expect(state.failures == 1)
        #expect(state.deadline.timeIntervalSinceNow > 58)
        #expect(await transport.bodies == saved.map { $0.1.body })
    }

    @Test func relaunchContinuesBackoffAfterMissedDeadline() async throws {
        var store = EventStore(root: root, delivery: delivery)
        _ = try store.append(EncodedEvent(event()))
        try store.deferDelivery(until: .now.addingTimeInterval(-1), failures: 6)
        let recorder = Recorder(statuses: [503])
        let queue = EventQueue(delivery: delivery, root: root) { try await recorder.upload($0) }
        try await queue.resume()
        for _ in 0..<150 {
            if try store.retryState()?.failures == 7 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await queue.stop()
        let state = try #require(try store.retryState())
        #expect(state.failures == 7)
        #expect(state.deadline.timeIntervalSinceNow > 60)
        #expect(await recorder.sizes == [1])
        #expect(try store.restore().count == 1)
    }

    @Test func invalidRetryFileDoesNotBlockStoredEvents() throws {
        var store = EventStore(root: root, delivery: delivery)
        let payload = event()
        _ = try store.append(EncodedEvent(payload))
        let retry = store.directory.appending(path: "retry")
        for invalid in ["", "NaN", "infinity", "invalid", "1e100"] {
            try invalid.write(to: retry, atomically: true, encoding: .utf8)
            #expect(try store.retryState() == nil)
        }
        let deadline = Date.now.addingTimeInterval(120)
        try String(deadline.timeIntervalSince1970).write(to: retry, atomically: true, encoding: .utf8)
        let saved = try #require(try store.retryState())
        #expect(saved.deadline.timeIntervalSince1970 == deadline.timeIntervalSince1970)
        #expect(try store.restore().map { $0.1.id } == [payload.id])
    }

    @Test func invalidKeyDiscardsOnlyItsOwnBacklog() async throws {
        var store = EventStore(root: root, delivery: delivery)
        let other = EventDelivery(baseURL: delivery.baseURL, projectKey: "other")
        var preserved = EventStore(root: root, delivery: other)
        _ = try preserved.append(EncodedEvent(event()))
        for _ in 0..<70 { _ = try store.append(EncodedEvent(event())) }
        let queue = EventQueue(delivery: delivery, root: root) { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 401, httpVersion: nil,
                headerFields: ["Notify-Project-Key": "invalid"]))
            return (Data(), response)
        }
        for _ in 0..<2 {
            await #expect(throws: Notify.DeliveryError.rejected(401)) {
                try await queue.send(event())
            }
        }
        #expect(try store.restore().isEmpty)
        #expect(try preserved.restore().count == 1)
    }

    @Test func permanentBatchRejectionDoesNotSplitOrReplay() async throws {
        var store = EventStore(root: root, delivery: delivery)
        _ = try store.append(EncodedEvent(event()))
        let transport = Recorder(statuses: [401])
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        await #expect(throws: Notify.DeliveryError.rejected(401)) {
            try await queue.send(event())
        }
        await queue.stop()
        #expect(await transport.sizes == [2])
        #expect(try store.restore().isEmpty)
        #expect(try store.retryState() == nil)
    }

    // The recorder returns local receipts so network jitter cannot change the batch sizes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NOTIFY_BATCH_BENCHMARK"] == "1"))
    func pacedBatching() async throws {
        for rate in [10, 25, 50] {
            let transport = Recorder()
            let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
            let payloads = (0..<(rate * 3)).map { _ in event() }
            let start = ContinuousClock.now
            var latencies = [Duration]()
            try await withThrowingTaskGroup(of: Duration.self) { group in
                for (index, payload) in payloads.enumerated() {
                    try await Task.sleep(until: start + .milliseconds(index * 1000 / rate), clock: .continuous)
                    group.addTask {
                        let sent = ContinuousClock.now
                        let id = try await queue.send(payload)
                        #expect(id == payload.id)
                        return sent.duration(to: .now)
                    }
                }
                for try await latency in group { latencies.append(latency) }
            }
            await queue.stop()
            let sizes = await transport.sizes
            #expect(sizes.reduce(0, +) == payloads.count)
            #expect(sizes.allSatisfy { (1...50).contains($0) })
            let p95 = latencies.sorted()[(latencies.count * 95 - 1) / 100]
            print("rate=\(rate) events=\(payloads.count) uploads=\(sizes.count) p95=\(p95)")
        }
    }

    @Test func burstCombinesEventsAcrossTheInitialWindow() async throws {
        let transport = Recorder()
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        let first = event(), second = event(), third = event()
        async let a = queue.send(first)
        async let b = queue.send(second)
        try await Task.sleep(for: .milliseconds(90))
        let c = try await queue.send(third)
        let ids = try await [a, b, c]
        #expect(ids == [first.id, second.id, third.id])
        #expect(await transport.sizes == [3])
        await queue.stop()
    }

    @Test func restoredBatchRespectsRequestByteLimit() async throws {
        let transport = Recorder()
        var store = EventStore(root: root, delivery: delivery)
        for _ in 0..<5 {
            _ = try store.append(EncodedEvent(largeEvent()))
        }
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        _ = try await queue.send(event())
        #expect(await transport.sizes == [4, 2])
        await queue.stop()
        #expect(try store.restore().isEmpty)
    }

    @Test func combinesBurstsAndVerifiesEveryID() async throws {
        let transport = Recorder()
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        let events = (0..<56).map { _ in event() }
        let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
            for event in events { group.addTask { try await queue.send(event) } }
            var results = Set<UUID>()
            for try await id in group { results.insert(id) }
            return results
        }
        #expect(ids == Set(events.map(\.id)))
        let sizes = await transport.sizes
        #expect(sizes.allSatisfy { $0 <= 50 })
        #expect(sizes.count < events.count)
        #expect(sizes.reduce(0, +) == events.count)
    }

    @Test func splitsRejectedBatchWithoutChangingIDs() async throws {
        let transport = Recorder(statuses: [413])
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        let first = event(), second = event()
        async let a = queue.send(first)
        async let b = queue.send(second)
        let result = try await [a, b]
        #expect(result == [first.id, second.id])
        #expect(await transport.sizes == [2, 1, 1])

        // A previous split shouldn't disable batching for the next burst.
        let third = event(), fourth = event()
        async let c = queue.send(third)
        async let d = queue.send(fourth)
        let next = try await [c, d]
        #expect(next == [third.id, fourth.id])
        #expect(await transport.sizes == [2, 1, 1, 2])
        await queue.stop()
    }

    @MainActor @Test func onlyFreshOptedInUploadsSignalActivity() async throws {
        let target = EventDelivery(baseURL: URL(string: "https://example.invalid")!, projectKey: "presence-test")
        let tracker = PresenceTracker(delivery: target)
        tracker.pause()
        #expect(PresenceTracker.heartbeatInterval == .seconds(300))
        let recorder = Recorder(statuses: [429, 200])
        let queue = EventQueue(delivery: target, root: root) { try await recorder.upload($0) }
        _ = try await queue.send(event(), presence: tracker)
        _ = try await queue.send(event(timestamp: .now.addingTimeInterval(-3600)), presence: tracker)
        tracker.stop()
        _ = try await queue.send(event(), presence: tracker)
        _ = try await queue.send(event())
        await queue.stop()
        #expect(await recorder.activityIDs == [target.installationID().uuidString, nil, nil, nil, nil])
    }

    @Test func simultaneousThrottlingSpreadsDeviceRetries() async throws {
        let destination = delivery
        let start = ContinuousClock.now + .milliseconds(200)
        let delays = try await withThrowingTaskGroup(of: Duration.self) { group in
            for index in 0..<40 {
                let payload = event()
                let folder = root.appending(path: "device-\(index)")
                group.addTask {
                    let recorder = Recorder(statuses: [429, 200], retryAfter: 1)
                    let queue = EventQueue(delivery: destination, root: folder) { request in
                        // Release the same throttle response to all waiting devices.
                        try await Task.sleep(until: start, clock: .continuous)
                        return try await recorder.upload(request)
                    }
                    let receipt = try await queue.send(payload)
                    await queue.stop()
                    #expect(receipt == payload.id)
                    let times = await recorder.times
                    try #require(times.count == 2)
                    #expect(Set(await recorder.bodies).count == 1)
                    var store = EventStore(root: folder, delivery: destination)
                    #expect(try store.restore().isEmpty)
                    #expect(try store.retryState() == nil)
                    return times[1] - times[0]
                }
            }
            var samples = [Duration]()
            for try await sample in group { samples.append(sample) }
            return samples.sorted()
        }
        try #require(delays.count == 40)
        let earliest = try #require(delays.first)
        let latest = try #require(delays.last)
        #expect(earliest >= .seconds(1))
        #expect(latest - earliest > .milliseconds(250))
        print("Retry spread across 40 devices: first=\(earliest), last=\(latest)")
    }

    @Test func retriesIdenticalBytesAfterRateLimit() async throws {
        let transport = Recorder(statuses: [429, 200])
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        let payload = event()
        let id = try await queue.send(payload)
        #expect(id == payload.id)
        let bodies = await transport.bodies
        try #require(bodies.count == 2)
        #expect(bodies[0] == bodies[1])
    }

    @Test func queueRejectsExcessWorkDuringAnUpload() async {
        // Hold the first response until the count limit is reached.
        let (signal, gate) = AsyncStream.makeStream(of: Void.self)
        let recorder = Recorder(statuses: [429], retryAfter: 60)
        let queue = EventQueue(delivery: delivery, root: root) { request in
            for await _ in signal { break }
            return try await recorder.upload(request)
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            gate.finish()
        }
        defer { timeout.cancel() }
        let payload = event()
        let refused = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<201 {
                group.addTask {
                    do {
                        _ = try await queue.send(payload)
                        Issue.record("Unexpected receipt")
                    } catch Notify.DeliveryError.queueFull {
                        gate.finish()
                        return true
                    } catch Notify.DeliveryError.throttled {
                        return false
                    } catch { Issue.record(error) }
                    return false
                }
            }
            var count = 0
            for await full in group where full { count += 1 }
            return count
        }
        #expect(refused == 1)
        #expect(await recorder.sizes.count == 1)
        await queue.stop()
    }

    @Test func longCooldownRejectsNewEventsWithoutSending() async {
        let transport = Recorder(statuses: [429], retryAfter: 60)
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        for _ in 0..<2 {
            do {
                _ = try await queue.send(event())
                Issue.record("Expected throttling")
            } catch Notify.DeliveryError.throttled(let delay) {
                #expect(delay > 30)
            } catch { Issue.record(error) }
        }
        #expect(await transport.sizes == [1])
        await queue.stop()
    }

    @Test func byteLimitSurvivesRestartAndRejectsOnlyTheExcess() async throws {
        let recorder = Recorder(statuses: [503], retryAfter: 60)
        let queue = EventQueue(delivery: delivery, root: root) { try await recorder.upload($0) }
        let items = (0..<16).map { _ in largeEvent() }
        for item in items {
            do {
                _ = try await queue.send(item)
                Issue.record("Expected a pending delivery")
            } catch Notify.DeliveryError.throttled { }
        }
        await queue.stop()
        let resumed = EventQueue(delivery: delivery, root: root) { try await recorder.upload($0) }
        await #expect(throws: Notify.DeliveryError.queueFull) {
            try await resumed.send(largeEvent())
        }
        let small = event()
        await #expect(throws: Notify.DeliveryError.queued(id: small.id)) {
            try await resumed.send(small)
        }
        await resumed.stop()
        var store = EventStore(root: root, delivery: delivery)
        let records = try store.restore()
        #expect(records.map { $0.1.id } == items.map(\.id) + [small.id])
        #expect(records.reduce(0) { $0 + $1.1.body.count } <= 1024 * 1024)
        #expect(await recorder.sizes == [1])
    }

    @Test func repeatedThrottlingHonorsServerDelayAndRetriesUnchangedBytes() async throws {
        let recorder = Recorder(statuses: [429, 503, 200], retryAfter: 2)
        let queue = EventQueue(delivery: delivery, root: root) { try await recorder.upload($0) }
        let payload = event()
        let id = try await queue.send(payload)
        #expect(id == payload.id)
        let times = await recorder.times
        try #require(times.count == 3)
        #expect(times[1] - times[0] >= .seconds(2))
        #expect(times[2] - times[1] >= .seconds(2))
        #expect(Set(await recorder.bodies).count == 1)
        await queue.stop()
    }

    @Test func invalidEventsNeverReachSharedBatch() async throws {
        let transport = Recorder()
        let queue = EventQueue(delivery: delivery, root: root) { try await transport.upload($0) }
        await #expect(throws: Notify.DeliveryError.rejected(400)) {
            try await queue.send(event(name: "contains spaces"))
        }
        await #expect(throws: Notify.DeliveryError.rejected(400)) {
            try await queue.send(event(title: String(repeating: "x", count: 201)))
        }
        let values = Array(repeating: Notify.Property.string(String(repeating: "🙂", count: 1_000)), count: 17)
        await #expect(throws: Notify.DeliveryError.rejected(413)) {
            try await queue.send(event(properties: ["list": .array(values)]))
        }
        await queue.stop()
        var store = EventStore(root: root, delivery: delivery)
        #expect(try store.restore().isEmpty)
        #expect(await transport.sizes.isEmpty)
    }
}

private actor Recorder {
    let statuses: [Int]
    let retryAfter: Int
    var times: [ContinuousClock.Instant] = []
    var activityIDs: [String?] = []
    var bodies: [Data] = []
    var sizes: [Int] = []

    init(statuses: [Int] = [], retryAfter: Int = 1) {
        self.statuses = statuses
        self.retryAfter = retryAfter
    }

    func upload(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try #require(request.httpBody)
        let url = try #require(request.url)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = json["events"] as? [[String: Any]] ?? [json]
        let ids = events.compactMap { $0["id"] as? String }
        #expect(url.path == (events.count == 1 ? "/v1/events" : "/v1/events/batch"))
        #expect(body.count <= 256 * 1024)
        let status = bodies.count < statuses.count ? statuses[bodies.count] : 200
        times.append(.now)
        activityIDs.append(request.value(forHTTPHeaderField: "Notify-Installation-ID"))
        bodies.append(body)
        sizes.append(ids.count)
        let reply = try #require(HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil,
            headerFields: ["Retry-After": String(retryAfter)]
        ))
        return (try JSONSerialization.data(withJSONObject: ["id": ids.first ?? "", "ids": ids]), reply)
    }
}

extension EventQueueTests {
    @Test func concurrentStoreKitReconciliationAndOfflineRetry() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let purchase = StorePurchase(id: 23, original: 23, product: "coins", type: "Consumable",
                                     environment: "Production", date: date, price: 1.25, currency: "USD")
        let transport = Recorder(statuses: [503], retryAfter: 1)
        let queue = EventQueue(delivery: delivery, root: root, catalog: nil) { try await transport.upload($0) }
        try await queue.reconcileStoreKit(StoreSnapshot(), since: date)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    // Forwarding, an update and a foreground scan all converge here.
                    try await queue.reconcileStoreKit(StoreSnapshot(purchases: [purchase]),
                                                      since: date, detected: date.addingTimeInterval(50))
                }
            }
            try await group.waitForAll()
        }
        for _ in 0..<200 {
            if await transport.bodies.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        await queue.stop()
        let bodies = await transport.bodies
        try #require(bodies.count == 2)
        #expect(bodies[0] == bodies[1])
        let json = try #require(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        #expect(json["user_id"] == nil)
        #expect(json["name"] as? String == "purchase_completed")
        #expect(json["timestamp"] as? String == date.ISO8601Format())
        #expect(json["value"] as? Double == 1.25)
        let properties = try #require(json["properties"] as? [String: Any])
        #expect(properties["transaction_id"] as? String == "23")
        #expect(properties["detected_at"] as? String == date.addingTimeInterval(50).ISO8601Format())
        let ledger = try StoreLedger(directory: EventStore(root: root, delivery: delivery).directory, since: date)
        #expect(ledger.pending.isEmpty)
    }
}
