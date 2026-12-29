import Foundation
import StoreKit
import StoreKitTest
import Testing
import UIKit
import os
@testable import NotifyKit

@Suite(.serialized)
@MainActor
struct StoreKitIntegrationTests {
    private func session() throws -> SKTestSession {
        let url = try #require(Bundle.main.url(forResource: "NotifyKit", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        session.timeRate = .realTime
        return session
    }

    private enum CheckoutError: Error { case incomplete }

    private func purchase(_ id: String) async throws -> VerificationResult<Transaction> {
        let products = try await Product.products(for: [id])
        let product = try #require(products.first)
        guard case .success(let result) = try await product.purchase() else { throw CheckoutError.incomplete }
        let transaction = try result.payloadValue
        try #require(transaction.environment == .xcode)
        return result
    }

    @Test func sameDeviceConsumableForwardedTwice() async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        try await tracker.ready()
        let result = try await purchase("notify.credit")
        let credit = try result.payloadValue
        #expect(StorePurchase(result, includeTesting: false) == nil)
        await tracker.monitor.forward(result)
        await credit.finish()
        await tracker.monitor.forward(result)
        try await tracker.expect(["purchase_completed"])
        try await tracker.rescan()
        try await tracker.expect(["purchase_completed"])
    }

    @Test func trialConversionRenewalAndCancellation() async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        try await tracker.ready()
        let trial = try await session.buyProduct(identifier: "notify.monthly")
        await trial.finish()
        try await tracker.expect(["trial_started"])
        try session.disableAutoRenewForTransaction(identifier: UInt(trial.id))
        try await tracker.expect(["trial_started", "trial_cancelled"])
        try session.enableAutoRenewForTransaction(identifier: UInt(trial.id))
        let subscribed = ["trial_started", "trial_cancelled", "subscription_reactivated"]
        try await tracker.expect(subscribed)
        try session.forceRenewalOfSubscription(productIdentifier: trial.productID)
        try await tracker.expect(subscribed + ["trial_converted"])
        try session.forceRenewalOfSubscription(productIdentifier: trial.productID)
        let paid = subscribed + ["trial_converted", "subscription_renewed"]
        try await tracker.expect(paid)
        let latest = await Transaction.latest(for: trial.productID)
        let renewal = try #require(try latest?.payloadValue)
        try session.disableAutoRenewForTransaction(identifier: UInt(renewal.id))
        let cancelled = paid + ["subscription_cancelled"]
        try await tracker.expect(cancelled)
        try session.enableAutoRenewForTransaction(identifier: UInt(renewal.id))
        try await tracker.expect(cancelled + ["subscription_reactivated"])
        try session.disableAutoRenewForTransaction(identifier: UInt(renewal.id))
        let repeated = cancelled + ["subscription_reactivated", "subscription_cancelled"]
        try await tracker.expect(repeated)
        try await tracker.rescan()
        try await tracker.expect(repeated)
    }

    @Test func missedRenewalsAfterRelaunch() async throws {
        let session = try session()
        let trial = try await session.buyProduct(identifier: "notify.monthly")
        await trial.finish()
        let first = Tracker()
        defer { session.clearTransactions() }
        try await first.ready()
        try await first.rescan()
        try await first.expect([])
        first.monitor.stop()
        await first.queue.stop()
        // Force one period at a time. StoreKit can coalesce back-to-back
        // unfinished renewals before publishing them in Transaction.all.
        var renewals = [Transaction]()
        for count in 1...3 {
            try session.forceRenewalOfSubscription(productIdentifier: trial.productID)
            for _ in 0..<100 {
                renewals = []
                for await case .verified(let transaction) in Transaction.all
                    where transaction.originalID == trial.id && transaction.reason == .renewal {
                    renewals.append(transaction)
                }
                if renewals.count == count { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(renewals.count == count, "Missing renewal in StoreKit test history")
            renewals.sort { ($0.purchaseDate, $0.id) < ($1.purchaseDate, $1.id) }
            await renewals.last?.finish()
        }
        let reopened = Tracker(root: first.root)
        defer { reopened.stop() }
        try await reopened.ready()
        let recovered = ["trial_converted", "subscription_renewed", "subscription_renewed"]
        try await reopened.expect(recovered)
        #expect(await reopened.recorder.timestamps == renewals.map { $0.purchaseDate.ISO8601Format() })
        #expect(await reopened.recorder.transactions == renewals.map { String($0.id) })
        try await reopened.rescan()
        try await reopened.expect(recovered)
    }

    @Test func sameDevicePurchaseRefundAndReplay() async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        try await tracker.ready()
        let result = try await purchase("notify.lifetime")
        let purchase = try result.payloadValue
        await purchase.finish()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await tracker.expect(["purchase_completed"])
        await tracker.monitor.forward(result)
        await tracker.monitor.forward(result)
        try session.refundTransaction(identifier: UInt(purchase.id))
        try await tracker.expect(["purchase_completed", "purchase_refunded"])
        await tracker.monitor.forward(result)
        try await tracker.rescan()
        try await tracker.expect(["purchase_completed", "purchase_refunded"])
        // SKTestSession may reuse transaction zero after clearing local history.
        session.clearTransactions()
        let second = try await session.buyProduct(identifier: purchase.productID)
        await second.finish()
        try await tracker.rescan()
        try await tracker.expect(["purchase_completed", "purchase_refunded", "purchase_completed"])
    }
}

private final class Tracker {
    let since = Date.now
    let monitor: StoreMonitor
    let recorder = Recorder()
    let queue: EventQueue
    let root: URL

    init(root: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)) {
        self.root = root
        let delivery = EventDelivery(baseURL: URL(string: "https://example.invalid")!, projectKey: "test")
        queue = EventQueue(delivery: delivery, root: root) { [recorder] request in
            try await recorder.upload(request)
        }
        monitor = StoreMonitor(includeTesting: true, needsHistory: { [queue] in
            await queue.needsStoreHistory(for: $0)
        }) { [queue, since, recorder] snapshot in
            do {
                try await queue.reconcileStoreKit(snapshot, since: since)
                if snapshot.isFullScan { await recorder.scanned() }
            } catch { Issue.record(error) }
        }
    }

    func stop() {
        monitor.stop()
        Task { [queue, root] in
            await queue.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    func ready() async throws {
        for _ in 0..<100 {
            if await recorder.scans > 0 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(await recorder.scans > 0, "Missing baseline")
    }

    func rescan() async throws {
        let previous = await recorder.scans
        monitor.requestScan()
        for _ in 0..<100 {
            if await recorder.scans > previous { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(await recorder.scans > previous)
        try await Task.sleep(for: .milliseconds(400))
    }

    func expect(_ names: [String], timeout: Int = 5) async throws {
        for _ in 0..<(timeout * 20) {
            if await recorder.names.count >= names.count { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let actual = await recorder.names
        try #require(actual == names)
    }
}

private actor Recorder {
    var names: [String] = []
    var userIDs: [String?] = []
    var timestamps: [String] = []
    var transactions: [String] = []
    var products: [String] = []
    var ids: [UUID] = []
    var seen = Set<String>()
    var scans = 0
    func scanned() { scans += 1 }

    func upload(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = json["events"] as? [[String: Any]] ?? [json]
        let ids = events.compactMap { $0["id"] as? String }
        #expect(ids.count == events.count)
        for id in ids {
            self.ids.append(try #require(UUID(uuidString: id)))
            let inserted = seen.insert(id).inserted
            #expect(inserted, "Duplicate delivery of \(id)")
        }
        for event in events {
            let properties = try #require(event["properties"] as? [String: Any])
            #expect(properties["environment"] as? String == "Xcode")
            products.append(try #require(properties["product_id"] as? String))
            transactions.append(try #require(properties["transaction_id"] as? String))
            if let product = properties["product_id"] as? String {
                let prices = ["notify.monthly": 4.99, "notify.basic": 4.99, "notify.yearly": 39.99,
                              "notify.pro": 9.99, "notify.lifetime": 24.99, "notify.credit": 0.99]
                let expected = properties["offer_payment_mode"] as? String == "FREE_TRIAL" ? 0 : prices[product]
                #expect(properties["price"] as? Double == expected)
                #expect(properties["currency"] as? String == "USD")
            }
            userIDs.append(event["user_id"] as? String)
            if !["trial_started", "subscription_started", "subscription_resubscribed", "purchase_completed"]
                .contains(event["name"] as? String ?? "") {
                #expect(event["user_id"] == nil)
            }
            if ["subscription_billing_issue", "subscription_billing_recovered"].contains(event["name"] as? String ?? "") {
                #expect(event["value"] == nil)
            }
            if ["trial_converted", "subscription_renewed"].contains(event["name"] as? String ?? "") {
                #expect(event["value"] as? Double == 4.99)
                #expect(event["unit"] as? String == "USD")
            }
        }
        timestamps += events.compactMap { $0["timestamp"] as? String }
        names += events.compactMap { $0["name"] as? String }
        let receipt = try JSONSerialization.data(withJSONObject: ["id": ids.first ?? "", "ids": ids])
        return (receipt, HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
    }
}
extension StoreKitIntegrationTests {
    private func startBasic(_ session: SKTestSession, _ tracker: Tracker) async throws -> Transaction {
        try await tracker.ready()
        let basic = try await session.buyProduct(identifier: "notify.basic")
        await basic.finish()
        try await tracker.expect(["subscription_started"])
        return basic
    }

    private func status(
        _ state: Product.SubscriptionInfo.RenewalState
    ) async throws -> Product.SubscriptionInfo.Status {
        let statuses = try await Product.SubscriptionInfo.status(for: "710000")
        let current = try #require(statuses.first { $0.state == state })
        _ = try current.transaction.payloadValue
        _ = try current.renewalInfo.payloadValue
        return current
    }

    @Test(arguments: [false, true])
    func billingRetryAndRecovery(grace: Bool) async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        let basic = try await startBasic(session, tracker)
        session.shouldEnterBillingRetryOnRenewal = true
        session.billingGracePeriodIsEnabled = grace
        try session.forceRenewalOfSubscription(productIdentifier: basic.productID)
        let failed = ["subscription_started", "subscription_billing_issue"]
        try await tracker.expect(failed)
        let retry = try await status(grace ? .inGracePeriod : .inBillingRetryPeriod)
        let info = try retry.renewalInfo.payloadValue
        #expect((info.gracePeriodExpirationDate != nil) == grace)
        try await tracker.rescan()
        try await tracker.expect(failed)
        let issue = try #require(session.allTransactions().first { $0.hasPurchaseIssue })
        try session.resolveIssueForTransaction(identifier: issue.identifier)
        let recovered = failed + ["subscription_renewed", "subscription_billing_recovered"]
        try await tracker.expect(recovered)
        let active = try await status(.subscribed)
        let payment = try active.transaction.payloadValue
        #expect(await tracker.recorder.transactions.suffix(2) == [String(payment.id), String(payment.id)])
        await payment.finish()
        try await tracker.rescan()
        try await tracker.expect(recovered)
    }

    @Test func expirationAndResubscription() async throws {
        let session = try session()
        // Use an elapsed StoreKit period so the signed status and access end agree.
        session.timeRate = .oneRenewalEveryTenSeconds
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        let basic = try await startBasic(session, tracker)
        try session.disableAutoRenewForTransaction(identifier: UInt(basic.id))
        let cancelled = ["subscription_started", "subscription_cancelled"]
        try await tracker.expect(cancelled)
        let end = try #require(basic.expirationDate)
        let expired = cancelled + ["subscription_expired"]
        try await tracker.expect(expired, timeout: 16)
        _ = try await status(.expired)
        #expect(await tracker.recorder.timestamps.last == end.ISO8601Format())
        let returning = try await session.buyProduct(identifier: basic.productID)
        await returning.finish()
        #expect(returning.purchaseDate > end)
        try await tracker.rescan()
        try await tracker.expect(expired + ["subscription_resubscribed"])
        #expect(await tracker.recorder.transactions.last == String(returning.id))
    }

    @Test func immediateUpgradeAndScheduledDowngrade() async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        let basic = try await startBasic(session, tracker)
        let pro = try await session.buyProduct(identifier: "notify.pro")
        await pro.finish()
        let upgraded = ["subscription_started", "subscription_started"]
        try await tracker.expect(upgraded)
        #expect(await tracker.recorder.products == [basic.productID, pro.productID])
        #expect(pro.originalID == basic.originalID)
        #expect(pro.reason == .purchase)
        _ = try await session.buyProduct(identifier: basic.productID)
        let scheduled = try await status(.subscribed)
        #expect(try scheduled.transaction.payloadValue.id == pro.id)
        #expect(try scheduled.renewalInfo.payloadValue.autoRenewPreference == basic.productID)
        try await tracker.rescan()
        try await tracker.expect(upgraded)
        try session.forceRenewalOfSubscription(productIdentifier: pro.productID)
        try await tracker.expect(upgraded + ["subscription_renewed"])
        let current = try await status(.subscribed)
        let downgrade = try current.transaction.payloadValue
        #expect(downgrade.productID == basic.productID)
        #expect(downgrade.reason == .renewal)
        await downgrade.finish()
        try await tracker.rescan()
        try await tracker.expect(upgraded + ["subscription_renewed"])
        #expect(await tracker.recorder.products == [basic.productID, pro.productID, basic.productID])
        #expect(await tracker.recorder.transactions == [basic.id, pro.id, downgrade.id].map(String.init))
    }

    @Test func repurchaseAfterShortenedPeriod() async throws {
        let session = try session()
        let tracker = Tracker()
        defer { tracker.stop(); session.clearTransactions() }
        let basic = try await startBasic(session, tracker)
        try session.expireSubscription(productIdentifier: basic.productID)
        let returning = try await session.buyProduct(identifier: basic.productID)
        await returning.finish()
        try await tracker.rescan()
        try await tracker.expect(["subscription_started", "subscription_resubscribed"])
    }
}

/// Record the first durable detection and join it to the actual HTTP event ID.
/// The recorder deliberately acknowledges duplicates rather than hiding them.
private final class DetectionTrace: Sendable {
    struct Sample: Sendable {
        let source: StoreSnapshot.Source
        let date: Date
        let ids: [UUID]
    }
    private let samples = OSAllocatedUnfairLock(initialState: [Sample]())
    func record(_ source: StoreSnapshot.Source, _ date: Date, _ ids: [UUID]) {
        samples.withLock { $0.append(Sample(source: source, date: date, ids: ids)) }
    }
    var all: [Sample] { samples.withLock { $0 } }
}

@MainActor
private final class AutomaticHost {
    let trace = DetectionTrace()
    let recorder = Recorder()
    let root: URL
    private let key = "ntf_dev_" + String(repeating: "a", count: 96)
    private var observers = [NSObjectProtocol]()
    private(set) var activations = 0
    private(set) var resignations = 0

    init(root: URL = .temporaryDirectory.appending(path: UUID().uuidString)) {
        self.root = root
        Notify.testQueue = { [recorder, trace] delivery in
            #expect(delivery.baseURL.host == "notify-server-sh3y.onrender.com")
            return EventQueue(delivery: delivery, root: root, observation: .init(record: { source, date, ids in
                trace.record(source, date, ids)
            })) { request in try await recorder.upload(request) }
        }
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] notification in
                MainActor.assumeIsolated {
                    if notification.name == UIApplication.didBecomeActiveNotification { self?.activations += 1 }
                    else { self?.resignations += 1 }
                }
            })
        }
        configure()
    }

    func configure() {
        Notify.configure(key, trackStoreKit: true, includeStoreKitTesting: true)
    }

    func close(preserve: Bool = false) {
        Notify.configure("")
        Notify.testQueue = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if !preserve { try? FileManager.default.removeItem(at: root) }
    }

    func waitFor(_ source: StoreSnapshot.Source, count: Int = 1) async throws {
        for _ in 0..<250 {
            if trace.all.filter({ $0.source == source }).count >= count { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(trace.all.filter { $0.source == source }.count >= count)
    }

    func report(_ label: String, since date: Date) async {
        let names = await recorder.names
        let ids = await recorder.ids
        let transactions = await recorder.transactions
        let samples = trace.all
        print("MEASURE", label, "active", UIApplication.shared.applicationState == .active,
              "activations", activations, "resignations", resignations,
              "elapsed", Int(Date.now.timeIntervalSince(date) * 1000), "checks", samples.map { $0.source.rawValue })
        for (index, id) in ids.enumerated() {
            guard let sample = samples.first(where: { $0.ids.contains(id) }),
                  label == "payment-sheet" || sample.date >= date.addingTimeInterval(-0.02) else { continue }
            print("MEASURE", label, names[index], transactions[index], sample.source.rawValue,
                  Int((sample.date.timeIntervalSince(date) * 1000).rounded()), "ms")
        }
    }
}

extension StoreKitIntegrationTests {
    @Test func continuousActivity() async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        try await host.waitFor(.launch)
        let start = Date.now
        try #require(UIApplication.shared.applicationState == .active)
        print("MEASURE beginning 180 second continuous activity")
        try await Task.sleep(for: .seconds(180))
        try #require(host.activations == 0 && host.resignations == 0)
        try #require(UIApplication.shared.applicationState == .active)
        #expect(host.trace.all.filter { $0.source == .delayed }.count == 3)
        #expect(host.trace.all.filter { $0.source == .launch }.count == 1)
        await host.report("idle", since: start)
        let orders = ["notify.lifetime", "notify.credit", "notify.basic", "notify.yearly", "notify.monthly"]
        var paid = [String]()
        var ids = [String]()
        for product in orders {
            let result = try await purchase(product)
            let completed = Date.now
            let transaction = try result.payloadValue
            await transaction.finish()
            try await Task.sleep(for: .seconds(3))
            await host.report(product, since: completed)
            if transaction.productType == .autoRenewable {
                paid.append(product == "notify.monthly" ? "trial_started" : "subscription_started")
                ids.append(String(transaction.id))
            }
        }
        try await Task.sleep(for: .seconds(5))
        try #require(host.activations == 0 && host.resignations == 0)
        try #require(UIApplication.shared.applicationState == .active)
        #expect(host.trace.all.filter { $0.source == .delayed }.count == 3)
        let observed = await host.recorder.names
        #expect(observed.filter { $0 != "purchase_completed" } == paid)
        #expect(await host.recorder.transactions.suffix(3) == ids)
        await host.report("final", since: start)
    }
}

extension AutomaticHost {
    func verify(_ expected: [String], label: String, since start: Date,
                transaction: Transaction? = nil, seconds: Int = 5) async throws {
        for _ in 0..<(seconds * 20) {
            if await recorder.names.count >= expected.count { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await report(label, since: start)
        let received = await recorder.names
        try #require(received == expected)
        if let transaction {
            #expect(await recorder.transactions.last == String(transaction.id))
            #expect(await recorder.products.last == transaction.productID)
        }
    }

    func restart() async throws {
        let launches = trace.all.filter { $0.source == .launch }.count
        Notify.configure("")
        configure()
        try await waitFor(.launch, count: launches + 1)
        try await Task.sleep(for: .milliseconds(500))
    }
}

extension StoreKitIntegrationTests {
    @Test(arguments: ["notify.monthly", "notify.basic", "notify.yearly", "notify.lifetime", "notify.credit"])
    func naturalCheckout(product: String) async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        let result = try await purchase(product)
        let completed = Date.now
        let transaction = try result.payloadValue
        await transaction.finish()
        let name = product == "notify.monthly" ? "trial_started" :
            product == "notify.lifetime" || product == "notify.credit" ? "purchase_completed" : "subscription_started"
        if product == "notify.credit" {
            try await Task.sleep(for: .seconds(9))
            await host.report("finished-credit", since: completed)
            let reports = await host.recorder.names
            #expect(reports.isEmpty || reports == [name])
            if !reports.isEmpty { #expect(await host.recorder.transactions == [String(transaction.id)]) }
        } else {
            try await host.verify([name], label: "natural-" + product, since: completed, transaction: transaction, seconds: 10)
            try await host.waitFor(.delayed, count: 3)
            try await Task.sleep(for: .milliseconds(400))
            #expect(await host.recorder.names == [name])
            guard let queue = Notify.eventQueue else { throw Notify.DeliveryError.unconfigured }
            let expectedID = try queue.delivery.anonymousUserID()
            #expect(await host.recorder.userIDs == [expectedID])
        }
        #expect(host.activations == 0 && host.resignations == 0)
        #expect(UIApplication.shared.applicationState == .active)
        let before = await host.recorder.names
        try await host.restart()
        #expect(await host.recorder.names == before)
    }

    @Test(arguments: [true, false]) func combinedForwarding(automaticIDs: Bool) async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        try await host.waitFor(.launch)
        guard let queue = Notify.eventQueue else { throw Notify.DeliveryError.unconfigured }
        Notify.configure(queue.delivery.projectKey, baseURL: queue.delivery.baseURL,
                         generateAnonymousUserID: automaticIDs, trackStoreKit: true, includeStoreKitTesting: true)
        let expectedID = automaticIDs ? try queue.delivery.anonymousUserID() : nil
        let result = try await purchase("notify.lifetime")
        let completed = Date.now
        let transaction = try result.payloadValue
        await Notify.track(transaction: result)
        await transaction.finish()
        await Notify.track(transaction: result)
        try await host.verify(["purchase_completed"], label: "forwarded", since: completed, transaction: transaction)
        #expect(await host.recorder.userIDs == [expectedID])
        try await host.restart()
        #expect(await host.recorder.names == ["purchase_completed"])
    }

    @Test func sameDeviceLifecycle() async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        try await host.waitFor(.launch)
        let result = try await purchase("notify.monthly")
        var action = Date.now
        let trial = try result.payloadValue
        await trial.finish()
        var expected = ["trial_started"]
        try await host.verify(expected, label: "trial", since: action, transaction: trial)
        action = .now
        try session.disableAutoRenewForTransaction(identifier: UInt(trial.id))
        expected.append("trial_cancelled")
        try await host.verify(expected, label: "cancel-trial", since: action, transaction: trial)
        action = .now
        try session.enableAutoRenewForTransaction(identifier: UInt(trial.id))
        expected.append("subscription_reactivated")
        try await host.verify(expected, label: "reactivate", since: action, transaction: trial)
        for name in ["trial_converted", "subscription_renewed"] {
            action = .now
            try session.forceRenewalOfSubscription(productIdentifier: trial.productID)
            expected.append(name)
            try await host.verify(expected, label: name, since: action)
            let latest = await Transaction.latest(for: trial.productID)
            let renewal = try #require(try latest?.payloadValue)
            #expect(await host.recorder.transactions.last == String(renewal.id))
            await renewal.finish()
        }
        let latest = await Transaction.latest(for: trial.productID)
        let paid = try #require(try latest?.payloadValue)
        action = .now
        try session.disableAutoRenewForTransaction(identifier: UInt(paid.id))
        expected.append("subscription_cancelled")
        try await host.verify(expected, label: "cancel-paid", since: action, transaction: paid)
        try await host.restart()
        #expect(await host.recorder.names == expected)
    }

    @Test func automaticRefund() async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        let result = try await purchase("notify.lifetime")
        let completed = Date.now
        let item = try result.payloadValue
        await item.finish()
        try await host.verify(["purchase_completed"], label: "before-refund", since: completed, transaction: item)
        let action = Date.now
        try session.refundTransaction(identifier: UInt(item.id))
        let expected = ["purchase_completed", "purchase_refunded"]
        try await host.verify(expected, label: "refund", since: action, transaction: item)
        try await host.restart()
        #expect(await host.recorder.names == expected)
    }
}

extension StoreKitIntegrationTests {
    @Test func automaticExpiration() async throws {
        let session = try session()
        session.timeRate = .oneRenewalEveryTenSeconds
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        try await host.waitFor(.launch)
        let basic = try await purchase("notify.basic").payloadValue
        let completed = Date.now
        await basic.finish()
        try await host.verify(["subscription_started"], label: "start", since: completed, transaction: basic)
        let action = Date.now
        try session.disableAutoRenewForTransaction(identifier: UInt(basic.id))
        let cancelled = ["subscription_started", "subscription_cancelled"]
        try await host.verify(cancelled, label: "cancel", since: action, transaction: basic)
        let end = try #require(basic.expirationDate)
        let expired = cancelled + ["subscription_expired"]
        try await host.verify(expired, label: "expiration", since: end, transaction: basic, seconds: 16)
        #expect(await host.recorder.timestamps.last == end.ISO8601Format())
        #expect(host.activations == 0 && host.resignations == 0)
        try await host.restart()
        #expect(await host.recorder.names == expired)
    }

    @Test func configurationLifetime() async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        let original = { [weak monitor = Notify.storeMonitor] in monitor }
        for _ in 0..<10 { host.configure() }
        #expect(original() === Notify.storeMonitor)
        try await host.waitFor(.launch)
        let key = "ntf_dev_" + String(repeating: "a", count: 96)
        Notify.configure(key, trackStoreKit: true)
        #expect(original() == nil)
        #expect(Notify.storeMonitor?.includeTesting == false)
        Notify.configure(key, trackStoreKit: false)
        #expect(Notify.storeMonitor == nil)
        Notify.configure("invalid", trackStoreKit: true)
        #expect(Notify.storeMonitor == nil)
        try await Task.sleep(for: .milliseconds(1250))
        #expect(host.trace.all.filter { $0.source == .launch }.count == 1)
        #expect(host.trace.all.allSatisfy { $0.source != .delayed })
    }
}

#if NOTIFY_LIFECYCLE
// Driven separately by lifecycle.sh. No synthetic notifications or SDK scan calls.
extension StoreKitIntegrationTests {
    private var launchRoot: URL { URL.applicationSupportDirectory.appending(path: "LifecycleTest") }
    private struct Checkout: Codable {
        let pid: Int32
        let date: Date
        let id: UInt64
    }

    private func lateCheckout(_ host: AutomaticHost) async throws -> Checkout {
        try await host.waitFor(.delayed, count: 3)
        let item = try await purchase("notify.lifetime").payloadValue
        let checkout = Checkout(pid: getpid(), date: .now, id: item.id)
        await item.finish()
        let credit = try await purchase("notify.credit").payloadValue
        await credit.finish()
        try await Task.sleep(for: .seconds(1))
        await host.report("before-transition", since: checkout.date)
        try #require(host.activations == 0 && host.resignations == 0)
        try #require(await host.recorder.names.isEmpty)
        return checkout
    }

    private func verifyRecovery(_ checkout: Checkout, _ host: AutomaticHost, source: StoreSnapshot.Source) async throws {
        try await host.verify(["purchase_completed"], label: source.rawValue, since: checkout.date)
        #expect(await host.recorder.transactions == [String(checkout.id)])
        #expect(await host.recorder.products == ["notify.lifetime"])
        let event = try #require(host.trace.all.first { !$0.ids.isEmpty })
        #expect(event.source == source)
        try await host.restart()
        #expect(await host.recorder.names == ["purchase_completed"])
    }

    // Run only with a person present to confirm the Xcode test purchase.
    @Test func visiblePaymentSheet() async throws {
        let session = try session()
        session.disableDialogs = false
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        try await host.waitFor(.delayed, count: 3)
        let item = try await purchase("notify.lifetime").payloadValue
        let completed = Date.now
        await item.finish()
        try await Task.sleep(for: .seconds(10))
        await host.report("payment-sheet", since: completed)
        if !(await host.recorder.names.isEmpty) {
            try await host.verify(["purchase_completed"], label: "sheet-detection", since: completed, transaction: item)
        }
    }

    @Test func foregroundRecovery() async throws {
        let session = try session()
        let host = AutomaticHost()
        defer { host.close(); session.clearTransactions() }
        let checkout = try await lateCheckout(host)
        print("MEASURE ready-for-background")
        try await host.waitFor(.activation)
        #expect(host.activations == 1 && host.resignations == 1)
        try await verifyRecovery(checkout, host, source: .activation)
    }

    @Test func beforeExit() async throws {
        let session = try session()
        defer { withExtendedLifetime(session) {} }
        try FileManager.default.createDirectory(at: launchRoot, withIntermediateDirectories: true)
        let host = AutomaticHost(root: launchRoot)
        defer { host.close(preserve: true) }
        let checkout = try await lateCheckout(host)
        try JSONEncoder().encode(checkout).write(to: launchRoot.appending(path: "checkout.json"))
    }

    @Test func afterLaunch() async throws {
        let checkout = try JSONDecoder().decode(Checkout.self, from: Data(contentsOf: launchRoot.appending(path: "checkout.json")))
        try #require(getpid() != checkout.pid)
        let url = try #require(Bundle.main.url(forResource: "NotifyKit", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        let host = AutomaticHost(root: launchRoot)
        defer { host.close(); session.clearTransactions() }
        try await verifyRecovery(checkout, host, source: .launch)
    }
}
#endif
