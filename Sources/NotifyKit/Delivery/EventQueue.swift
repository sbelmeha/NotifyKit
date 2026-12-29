import Foundation

/// One writer per destination. In-flight events remain in the queue until acknowledged.
actor EventQueue {
    typealias Upload = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct Pending {
        let file: URL
        let event: EncodedEvent
        var continuation: CheckedContinuation<UUID, Error>?
        // One-shot activity stays out of the durable event record.
        var activity: (tracker: PresenceTracker, expires: ContinuousClock.Instant)?
    }

    nonisolated let delivery: EventDelivery
    private let upload: Upload
    struct Observation: Sendable {
        let record: @Sendable (StoreSnapshot.Source, Date, [UUID]) -> Void
    }
    private let observation: Observation?
    private var store: EventStore
    private var pending: [Pending] = []
    private var queuedBytes = 0
    private var worker: Task<Void, Never>?
    private var storeLedger: StoreLedger?
    private var storeWorker: Task<Void, Never>?
    private let catalog: StoreCatalog?
    private var loaded = false
    private var stopped = false
    private var invalidKey = false
    private static let batchBytes = 256 * 1024 - 64
    private var batchLimit = 50
    private var nextRequest = Date.distantPast
    private var failures = 0
    private var throttled = false

    init(delivery: EventDelivery, root: URL = .applicationSupportDirectory, catalog: StoreCatalog? = StoreCatalog(),
         observation: Observation? = nil, upload: @escaping Upload = { try await EventDelivery.upload($0) }) {
        self.catalog = catalog
        self.delivery = delivery
        self.store = EventStore(root: root, delivery: delivery)
        self.upload = upload
        self.observation = observation
    }

    func resume() throws {
        guard !loaded, !stopped else { return }
        try delivery.validateEndpoint()
        let records = try store.restore()
        if !records.isEmpty, let retry = try store.retryState() {
            failures = retry.failures
            nextRequest = retry.deadline
            if nextRequest <= .now {
                // Many devices can come online together after missing a deadline.
                nextRequest = .now.addingTimeInterval(.random(in: 0...1))
            }
        }
        pending = records.map { Pending(file: $0.0, event: $0.1) }
        queuedBytes = pending.reduce(0) { $0 + $1.event.body.count }
        loaded = true
        schedule()
    }

    func stop() {
        stopped = true
        worker?.cancel()
        storeWorker?.cancel()
        releaseWaiters()
    }

    func rejectKey() async {
        guard !stopped else { return }
        invalidKey = true
        stopped = true
        worker?.cancel()
        storeWorker?.cancel()
        // The directory is scoped to this exact endpoint and key.
        try? FileManager.default.removeItem(at: store.directory)
        for item in pending {
            item.continuation?.resume(throwing: Notify.DeliveryError.rejected(401))
        }
        pending.removeAll()
        queuedBytes = 0
        await Notify.stopPresence(for: self)
        delivery.forgetInstallation()
    }

    func send(_ payload: EventPayload, presence: PresenceTracker? = nil) async throws -> UUID {
        try Task.checkCancellation()
        if invalidKey { throw Notify.DeliveryError.rejected(401) }
        guard !stopped else { throw Notify.DeliveryError.unconfigured }
        try resume()
        guard pending.count < 200 else { throw Notify.DeliveryError.queueFull }
        let event = try EncodedEvent(payload)
        guard queuedBytes + event.body.count <= 1024 * 1024 else { throw Notify.DeliveryError.queueFull }

        let file = try store.append(event)
        queuedBytes += event.body.count
        return try await withCheckedThrowingContinuation { continuation in
            // Backdated imports should not revive an inactive installation.
            let age = Date.now.timeIntervalSince(payload.timestamp)
            let activity = presence.flatMap { tracker -> (PresenceTracker, ContinuousClock.Instant)? in
                guard (0..<15).contains(age) else { return nil }
                return (tracker, .now.advanced(by: .seconds(15 - age)))
            }
            pending.append(Pending(file: file, event: event, continuation: continuation, activity: activity))
            if failures > 0 && nextRequest > .now {
                releaseWaiters(startingAt: pending.count - 1)
            }
            schedule()
        }
    }

    func needsStoreHistory(for purchase: StorePurchase) -> Bool {
        !stopped && (storeLedger?.needsHistory(for: purchase) ?? true)
    }

    // Keep the checkpoint and the durable queue on the same destination actor.
    // Product lookups may suspend, but only one worker consumes the pending prefix.
    func reconcileStoreKit(_ snapshot: StoreSnapshot, since: Date, detected: Date = .now,
                           identity: StoreLedger.Identity? = nil) throws {
        guard !stopped else { return }
        try resume()
        if storeLedger == nil { storeLedger = try StoreLedger(directory: store.directory, since: since) }
        if snapshot.source == .delayed && snapshot.purchases.isEmpty && snapshot.statuses.isEmpty {
            observation?.record(.delayed, detected, [])
            return
        }
        let previous = storeLedger?.pending.count ?? 0
        try storeLedger?.reconcile(snapshot, detected: detected, identity: identity)
        observation?.record(snapshot.source, detected, storeLedger?.pending.dropFirst(previous).map { $0.event.id } ?? [])
        scheduleStoreEvents()
    }

    private func scheduleStoreEvents() {
        guard !stopped, storeWorker == nil, pending.count < 200,
              let records = storeLedger?.pending.prefix(50), !records.isEmpty else { return }
        storeWorker = Task { [weak self, catalog] in
            let original = records.map(\.event)
            let events = await catalog?.enrich(original) ?? original
            guard !Task.isCancelled else { return }
            await self?.enqueueStoreEvents(events)
        }
    }

    private func enqueueStoreEvents(_ events: [StoreEvent]) {
        storeWorker = nil
        guard !stopped, let records = storeLedger?.pending else { return }
        var count = 0
        do {
            for (event, record) in zip(events, records) {
                if !pending.contains(where: { $0.event.id == event.id }) {
                    guard pending.count < 200 else { break }
                    let payload = event.payload(detected: record.detected)
                    guard let encoded = try? EncodedEvent(payload) else {
                        // A permanently invalid metadata field must not block later purchases.
                        count += 1
                        continue
                    }
                    guard queuedBytes + encoded.body.count <= 1024 * 1024 else { break }
                    let file = try store.append(encoded)
                    queuedBytes += encoded.body.count
                    pending.append(Pending(file: file, event: encoded))
                    schedule()
                }
                count += 1
            }
            guard count > 0 else { return }
            try storeLedger?.acknowledge(count)
            if let storeLedger, storeLedger.pending.isEmpty, storeLedger.needsRescan {
                // Restart only after making room. An offline queue must not poll StoreKit.
                Task { await Notify.rescanStoreKit(for: self) }
            }
            scheduleStoreEvents()
        } catch {
            // Keep the durable checkpoint for the next reconciliation.
        }
    }

    private func schedule() {
        guard !stopped, worker == nil, !pending.isEmpty else { return }
        let start = ContinuousClock.now
        let delay = max(0.05, nextRequest.timeIntervalSinceNow)
        worker = Task { [weak self] in
            do {
                try await Task.sleep(until: start + .seconds(delay), clock: .continuous)
                if await self?.canCombineBurst == true {
                    // Count pacing time toward the window. New arrivals cannot extend it.
                    try await Task.sleep(until: start + .milliseconds(200), clock: .continuous)
                }
            } catch { return }
            await self?.deliverNextBatch()
        }
    }

    private var canCombineBurst: Bool {
        failures == 0 && pending.count > 1 && pending.count < batchLimit && queuedBytes < Self.batchBytes
    }

    private func deliverNextBatch() async {
        guard !stopped else { return }
        defer {
            worker = nil
            schedule()
        }
        let events = nextBatch()
        do {
            var request = try delivery.request(for: events)
            if let tracker = takeActivity(for: events.count), let id = await tracker.activityID {
                request.includeAppVersion()
                request.setValue(id, forHTTPHeaderField: "Notify-Installation-ID")
            }
            guard !stopped else { return }
            nextRequest = .now.addingTimeInterval(max(0.1, Double(events.count) / 50))
            let (data, response) = try await upload(request)
            guard !stopped else { return }
            guard let http = response as? HTTPURLResponse else { throw Notify.DeliveryError.unexpectedResponse }
            if http.rejectsProjectKey {
                await rejectKey()
                return
            }
            switch http.statusCode {
            case 408, 425, 429, 500...599:
                retry(after: http.value(forHTTPHeaderField: "Retry-After"),
                      throttled: http.statusCode == 429 || http.statusCode == 503)
            case 400 where events.count > 1, 413 where events.count > 1:
                // Isolate a bad record or adapt to a smaller server burst limit.
                batchLimit = max(1, events.count / 2)
            case 400...499:
                finish(events.count, error: Notify.DeliveryError.rejected(http.statusCode))
            default:
                try delivery.verify(data, status: http.statusCode, expected: events.map(\.id))
                if delivery.embeddedProject == nil,
                   let raw = http.value(forHTTPHeaderField: "Notify-Project-ID"),
                   let project = UUID(uuidString: raw) {
                    await delivery.rememberProject(project)
                    guard !stopped else { return }
                }
                finish(events.count)
            }
        } catch {
            // A lost or invalid receipt is ambiguous. The server deduplicates by event ID.
            if !stopped { retry() }
        }
    }

    // Only the first attempt of a fresh batch can signal activity. Replays,
    // long backoffs and app relaunches must not extend the live window.
    private func takeActivity(for count: Int) -> PresenceTracker? {
        var latest: PresenceTracker?
        for index in 0..<count {
            if let activity = pending[index].activity, activity.expires > .now {
                latest = activity.tracker
            }
            pending[index].activity = nil
        }
        return latest
    }

    private func nextBatch() -> [EncodedEvent] {
        var bytes = 0
        var events: [EncodedEvent] = []
        for item in pending.prefix(batchLimit) {
            guard bytes + item.event.body.count <= Self.batchBytes else { break }
            bytes += item.event.body.count
            events.append(item.event)
        }
        return events
    }

    private func finish(_ count: Int, error: Error? = nil) {
        if failures > 0 { store.clearDelay() }
        failures = 0
        throttled = false
        for _ in 0..<count {
            let item = pending[0]
            do {
                try FileManager.default.removeItem(at: item.file)
            } catch CocoaError.fileNoSuchFile {
                // Already absent from disk.
            } catch {
                // Keep the queue bounded even if the filesystem becomes read-only.
                retry()
                return
            }
            pending.removeFirst()
            queuedBytes -= item.event.body.count
            if let error {
                item.continuation?.resume(throwing: error)
            } else {
                item.continuation?.resume(returning: item.event.id)
            }
        }
        if pending.isEmpty { batchLimit = 50 }
        scheduleStoreEvents()
    }

    private func retry(after hint: String? = nil, throttled: Bool = false) {
        self.throttled = throttled
        failures = min(failures + 1, RetryPolicy.maxFailures)
        let now = Date.now
        let seconds = RetryPolicy.delay(failures: failures, retryAfter: hint, now: now)
        nextRequest = min(.distantFuture, now.addingTimeInterval(seconds))
        try? store.deferDelivery(until: nextRequest, failures: failures)
        if !throttled || failures > 2 || seconds > 30 {
            releaseWaiters()
        }
    }

    private func releaseWaiters(startingAt start: Int = 0) {
        for index in start..<pending.count {
            guard let waiter = pending[index].continuation else { continue }
            pending[index].continuation = nil
            let error: Notify.DeliveryError = throttled
                ? .throttled(retryAfter: max(1, Int(nextRequest.timeIntervalSinceNow.rounded(.up))))
                : .queued(id: pending[index].event.id)
            waiter.resume(throwing: error)
        }
    }
}
