import Foundation
import StoreKit

@MainActor
public enum Notify {
    public enum DeliveryError: Error, Equatable, Sendable {
        case unconfigured
        case insecureEndpoint
        case rejected(Int)
        case unexpectedResponse
        case queueFull
        /// The event is on disk and NotifyKit will retry it automatically.
        case queued(id: UUID)
        case throttled(retryAfter: Int)
    }

    #if DEBUG
    // Hosted integration tests exercise configure with an isolated, offline transport.
    static var testQueue: ((EventDelivery) -> EventQueue)?
    #endif

    private(set) static var eventQueue: EventQueue?
    private(set) static var presence: PresenceTracker?
    private static var generatesAnonymousUserID = true
    private(set) static var storeMonitor: StoreMonitor?
    private static var storeSession: UUID?
    private static var identitySince = Date.distantPast
    private static var activation: Task<Void, Never>?

    /// Call on each launch with a project write key to resume delivery to Notify.
    /// By default, sends without a userID share a random ID scoped to this installation and project.
    /// Set generateAnonymousUserID to false to omit the ID unless explicitly supplied.
    /// Enable trackStoreKit to report verified purchases. New checkouts share the anonymous ID when enabled.
    /// Only production transactions qualify unless includeStoreKitTesting is set.
    public static func configure(
        _ key: String, trackActiveUsers: Bool = false,
        generateAnonymousUserID: Bool = true, trackStoreKit: Bool = false,
        includeStoreKitTesting: Bool = false
    ) {
        let hosted = EventDelivery.isWriteKey(key)
        configure(key, baseURL: hosted ? EventDelivery.notifyURL : nil,
                  trackActiveUsers: trackActiveUsers, generateAnonymousUserID: generateAnonymousUserID,
                  trackStoreKit: trackStoreKit, includeStoreKitTesting: includeStoreKitTesting)
    }

    // Internal so tests can use isolated transports and disposable loopback servers.
    static func configure(
        _ key: String, baseURL: URL?, trackActiveUsers: Bool = false,
        generateAnonymousUserID: Bool = true, trackStoreKit: Bool = false,
        includeStoreKitTesting: Bool = false
    ) {
        if generatesAnonymousUserID != generateAnonymousUserID { identitySince = .now }
        generatesAnonymousUserID = generateAnonymousUserID
        let delivery = baseURL.map { EventDelivery(baseURL: $0, projectKey: key) }
        // Presence can change even when the event queue stays configured.
        if trackActiveUsers, !key.isEmpty, let delivery, (try? delivery.validateEndpoint()) != nil {
            if presence?.delivery.baseURL != baseURL || presence?.delivery.projectKey != key {
                presence?.stop()
                presence = PresenceTracker(delivery: delivery)
            }
        } else {
            presence?.stop()
            presence = nil
        }

        defer {
            configureStoreKit(enabled: trackStoreKit, includeTesting: includeStoreKitTesting)
        }
        let previous = eventQueue
        if let previous, previous.delivery.baseURL == baseURL, previous.delivery.projectKey == key { return }

        stopStoreKit()
        if let delivery, !key.isEmpty {
            #if DEBUG
            eventQueue = testQueue?(delivery) ?? EventQueue(delivery: delivery)
            #else
            eventQueue = EventQueue(delivery: delivery)
            #endif
        } else {
            eventQueue = nil
        }

        // Serialize handoffs so switching back to a project cannot start two disk writers.
        let prior = activation
        let current = eventQueue
        activation = Task {
            await prior?.value
            await previous?.stop()
            if let current { try? await current.resume() }
        }
    }

    private static func stopStoreKit() {
        storeMonitor?.stop()
        storeMonitor = nil
        storeSession = nil
    }

    private static func configureStoreKit(enabled: Bool, includeTesting: Bool) {
        guard enabled, let queue = eventQueue,
              (try? queue.delivery.validateEndpoint()) != nil else {
            stopStoreKit()
            return
        }
        guard storeMonitor?.includeTesting != includeTesting else { return }
        stopStoreKit()
        let session = UUID()
        storeSession = session
        let since = Date.now
        let ready = activation
        storeMonitor = StoreMonitor(includeTesting: includeTesting, needsHistory: { purchase in
            await queue.needsStoreHistory(for: purchase)
        }) { @MainActor snapshot in
            await ready?.value
            guard storeSession == session, !Task.isCancelled else { return }
            let boundary = max(since, identitySince)
            var identity: StoreLedger.Identity?
            if generatesAnonymousUserID,
               snapshot.purchases.contains(where: { $0.date >= boundary }) ||
               snapshot.statuses.contains(where: { $0.purchase.date >= boundary }),
               let id = try? queue.delivery.anonymousUserID() {
                identity = .init(userID: id, since: boundary)
            }
            try? await queue.reconcileStoreKit(snapshot, since: since, identity: identity)
        }
    }

    /// Optionally forward Product.PurchaseResult.success's verification result.
    /// Ignored when disabled or unverified. The host remains responsible for finishing.
    public static func track(transaction: VerificationResult<Transaction>) async {
        await storeMonitor?.forward(transaction)
    }

    /// Forget the current destination’s anonymous ID, for example on logout.
    /// Events already queued keep their original IDs.
    public static func resetAnonymousUserID() {
        guard let queue = eventQueue else { return }
        identitySince = .now
        queue.delivery.forgetAnonymousUserID()
    }

    static func rescanStoreKit(for queue: EventQueue) {
        guard eventQueue === queue else { return }
        storeMonitor?.requestScan()
    }

    static func stopPresence(for queue: EventQueue) {
        guard eventQueue === queue else { return }
        presence?.stop()
        stopStoreKit()
    }

    static func rejectKey(from tracker: PresenceTracker) async {
        guard presence === tracker, let queue = eventQueue else { return }
        await activation?.value
        guard presence === tracker else { return }
        await queue.rejectKey()
    }

    /// Concurrent calls share bounded batches. Returns only after the server confirms this ID.
    /// A queued or throttled error means NotifyKit has retained the event for automatic retry.
    @discardableResult
    public static func send(
        _ name: String, title: String? = nil, description: String? = nil,
        icon: String? = nil, value: Decimal? = nil, unit: String? = nil,
        userID: String? = nil, properties: [String: Property]? = nil,
        id: UUID = UUID(), timestamp: Date = Date()
    ) async throws -> UUID {
        guard let queue = eventQueue else {
            throw DeliveryError.unconfigured
        }
        let tracker = presence
        // Capture identity before suspension so a reset or reconfiguration affects only later sends.
        let identity = try userID ?? (generatesAnonymousUserID ? queue.delivery.anonymousUserID() : nil)
        await activation?.value
        let event = EventPayload(
            id: id,
            timestamp: timestamp,
            name: name,
            title: title,
            description: description,
            icon: icon,
            value: value,
            unit: unit,
            userID: identity,
            properties: properties
        )
        return try await queue.send(event, presence: tracker)
    }
}
