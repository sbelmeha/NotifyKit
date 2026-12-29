import Foundation
import StoreKit
import Testing
@testable import NotifyKit

struct StoreHistoryTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func period(_ index: Int, trial: Bool = false) -> StorePurchase {
        let date = start.addingTimeInterval(Double(index) * 100)
        return StorePurchase(id: UInt64(index + 1), original: 1, product: "monthly", type: "Auto-Renewable",
                             environment: "Production", date: date, group: "premium",
                             expiration: date.addingTimeInterval(100), price: trial ? 0 : 5, currency: "USD",
                             offer: trial ? "introductory" : nil, mode: trial ? "FREE_TRIAL" : nil,
                             renewal: index != 0)
    }

    @Test func trialAndMissedRenewals() throws {
        var history = StoreHistory(since: start)
        #expect(history.record(period(0, trial: true))?.kind == .trial)
        #expect(history.record(period(1))?.kind == .converted)
        history = try JSONDecoder().decode(StoreHistory.self, from: JSONEncoder().encode(history))
        for index in 2...4 {
            let p = period(index)
            let event = history.record(p)
            #expect(event?.kind == .renewed)
            #expect(event?.occurred == p.date)
            #expect(history.record(p) == nil)
        }
    }

    @Test func baselineAndOffers() {
        var history = StoreHistory(since: start.addingTimeInterval(1))
        #expect(history.record(period(0, trial: true)) == nil)
        var free = period(1)
        free.price = 0
        free.offer = "promotional"
        free.mode = "FREE_TRIAL"
        #expect(history.record(free) == nil)
        #expect(history.record(period(2))?.kind == .converted)
        var returning = period(5)
        returning.renewal = false
        #expect(history.record(returning)?.kind == .resubscribed)
    }

    @Test(arguments: [true, false])
    func changes(trial: Bool) {
        var history = StoreHistory(since: start)
        let p = period(0, trial: trial)
        #expect(history.record(p)?.kind == (trial ? .trial : .started))
        func update(_ seconds: Double, _ renews: Bool, _ phase: StoreStatus.Phase = .active) -> StoreEvent? {
            let date = start.addingTimeInterval(seconds)
            let status = StoreStatus(purchase: p, phase: phase, renews: renews, signed: date)
            return history.record(status, detected: date).first
        }
        #expect(update(1, true) == nil)
        let first = update(2, false)
        #expect(first?.kind == (trial ? .trialCancelled : .cancelled))
        #expect(first?.occurred == nil)
        #expect(update(3, true)?.kind == .reactivated)
        #expect(update(2, false) == nil)
        let second = update(4, false)
        #expect(second?.kind == first?.kind)
        #expect(second?.id != first?.id)
        #expect(update(5, true)?.kind == .reactivated)
        #expect(update(6, true, .billing)?.kind == .billing)
        #expect(update(7, true, .billing) == nil)
        #expect(update(8, true)?.kind == .recovered)
        #expect(update(101, false, .expired)?.kind == .expired)
        #expect(update(102, false, .expired) == nil)
    }

    @Test(arguments: ["Consumable", "Non-Consumable"])
    func purchasesAndRefunds(type: String) {
        var history = StoreHistory(since: start)
        var p = StorePurchase(id: 44, original: 44, product: "item", type: type, environment: "Production", date: start)
        let event = history.record(p)
        #expect(event?.kind == .purchase)
        #expect(history.record(p) == nil)
        p.revoked = true
        #expect(history.record(p) == nil)
        p.refund = start.addingTimeInterval(10)
        let refund = history.record(p)
        #expect(refund?.kind == .refund)
        #expect(refund?.id != event?.id)
        #expect(history.record(p) == nil)
    }
}

extension StoreHistoryTests {
    @Test func checkoutIdentitySurvivesRestartAndExcludesHistory() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start.addingTimeInterval(-100))
        let old = StorePurchase(id: 99, original: 99, product: "coins", type: "Consumable",
                                environment: "Production", date: start.addingTimeInterval(-5))
        let snapshot = StoreSnapshot(purchases: [old, period(0, trial: true), period(1), period(2)])
        try ledger.reconcile(snapshot, detected: period(2).date, identity: .init(userID: "first", since: start))
        var reopened = try StoreLedger(directory: folder, since: start)
        try reopened.reconcile(snapshot, detected: period(2).date, identity: .init(userID: "second", since: start))
        #expect(reopened.pending.map { $0.event.userID } == [nil, "first", nil, nil])
    }

    @Test func checkpointBeforeAcknowledgement() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start.addingTimeInterval(1))
        let snapshot = StoreSnapshot(purchases: [period(2), period(0, trial: true), period(1), period(1)])
        try ledger.reconcile(snapshot, detected: start)
        let ids = ledger.pending.map { $0.event.id }
        var reopened = try StoreLedger(directory: folder, since: start.addingTimeInterval(500))
        try reopened.reconcile(snapshot, detected: start)
        #expect(reopened.pending.map { $0.event.kind } == [.converted, .renewed])
        #expect(reopened.pending.map { $0.event.id } == ids)
        try reopened.acknowledge(2)
        var restored = try StoreLedger(directory: folder, since: start)
        try restored.reconcile(snapshot, detected: start)
        #expect(restored.pending.isEmpty)
    }

    @Test func environments() {
        #expect(StorePurchase.accepts(.production, includeTesting: false))
        #expect(!StorePurchase.accepts(.sandbox, includeTesting: false))
        #expect(!StorePurchase.accepts(.xcode, includeTesting: false))
        #expect(StorePurchase.accepts(.sandbox, includeTesting: true))
    }
}

extension StoreHistoryTests {
    @Test func upgradeAndDowngrade() {
        var history = StoreHistory(since: start)
        var original = period(0, trial: true)
        original.upgraded = true
        #expect(history.record(original)?.kind == .trial)
        let upgrade = StorePurchase(id: 2, original: 1, product: "premium", type: original.type,
                                    environment: original.environment, date: start.addingTimeInterval(20),
                                    group: original.group, expiration: period(1).expiration, price: 10, renewal: false)
        #expect(history.record(upgrade)?.kind == .started)
        let stale = StoreStatus(purchase: original, phase: .expired, renews: false, signed: start)
        #expect(history.record(stale, detected: start.addingTimeInterval(110)).isEmpty)
        var downgrade = period(2)
        downgrade.offer = "promotional"
        downgrade.mode = "PAY_AS_YOU_GO"
        #expect(history.record(downgrade)?.kind == .renewed)
    }

    @Test func initialRenewalStateIsSilentAndSurvivesRestart() throws {
        let since = start.addingTimeInterval(10)
        var history = StoreHistory(since: since)
        let trial = period(0, trial: true)
        #expect(history.record(trial) == nil)
        let baseline = StoreStatus(purchase: trial, phase: .active, renews: true, signed: start)
        #expect(history.record(baseline, detected: since).isEmpty)
        var restored = try JSONDecoder().decode(StoreHistory.self, from: JSONEncoder().encode(history))
        let cancelled = StoreStatus(purchase: trial, phase: .active, renews: false, signed: since)
        #expect(restored.record(cancelled, detected: since).first?.kind == .trialCancelled)
        #expect(restored.record(cancelled, detected: since).isEmpty)
    }
}

extension DeliveryTests {
    @MainActor @Test func storeKitRequiresExplicitServerOptIn() throws {
        defer { Notify.configure("") }
        let url = URL(string: "https://example.invalid")!
        Notify.configure("store-test", baseURL: url)
        #expect(Notify.storeMonitor == nil)
        Notify.configure("store-test", baseURL: url, trackStoreKit: true)
        let monitor = try #require(Notify.storeMonitor)
        #expect(!monitor.includeTesting)
        Notify.configure("store-test", baseURL: url, trackStoreKit: true)
        #expect(Notify.storeMonitor === monitor)
        Notify.configure("store-test", baseURL: url)
        #expect(Notify.storeMonitor == nil)
        Notify.configure("invalid", trackStoreKit: true)
        #expect(Notify.storeMonitor == nil)
    }
}

extension StoreHistoryTests {
    @Test func sameDevicePurchaseOnNextActivation() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start)
        try ledger.reconcile(StoreSnapshot(), detected: start)
        let purchase = period(1)
        let active = StoreStatus(purchase: purchase, phase: .active, renews: true, signed: purchase.date)
        try ledger.reconcile(StoreSnapshot(purchases: [purchase, purchase], statuses: [active]),
                             detected: start.addingTimeInterval(120))
        try ledger.reconcile(StoreSnapshot(purchases: [purchase]), detected: start.addingTimeInterval(130))
        #expect(ledger.pending.count == 1)
        #expect(ledger.pending.first?.event.renews == true)
        #expect(ledger.pending.first?.event.occurred == purchase.date)
    }

    @Test func metadataDoesNotInventPriceOrCancellationDate() throws {
        var p = period(0)
        p.price = nil
        p.name = "Premium"
        let event = StoreEvent(.started, p, p.date)
        let payload = event.payload(detected: start)
        #expect(payload.value == nil)
        #expect(payload.properties?["price"] == nil)
        #expect(payload.description == "Premium")
        let observation = start.addingTimeInterval(45)
        let cancellation = StoreEvent(.cancelled, p, nil, renews: false, revision: start)
        let notice = cancellation.payload(detected: observation)
        #expect(notice.timestamp == observation)
        #expect(notice.properties?["occurred_at"] == nil)
        #expect(notice.description?.contains("Access until") == true)
        try notice.validate()
    }
}

extension StoreHistoryTests {
    @Test func gracePeriodEndsBeforeRetryStops() {
        var history = StoreHistory(since: start)
        let p = period(0)
        _ = history.record(p)
        let end = start.addingTimeInterval(120)
        let grace = StoreStatus(purchase: p, phase: .billing, renews: true,
                                signed: start.addingTimeInterval(100), graceEnd: end)
        #expect(history.record(grace, detected: grace.signed).first?.kind == .billing)
        let retry = StoreStatus(purchase: p, phase: .billing, renews: true, signed: end)
        #expect(history.record(retry, detected: end).isEmpty)
        let expired = StoreStatus(purchase: p, phase: .expired, renews: false, signed: end.addingTimeInterval(50))
        let events = history.record(expired, detected: expired.signed)
        #expect(events.map(\.kind) == [.expired])
        #expect(events.first?.occurred == end)
    }
}

extension StoreHistoryTests {
    @Test func independentSubscriptionsInOneGroup() {
        var history = StoreHistory(since: start)
        let trial = period(0, trial: true)
        _ = history.record(trial)
        let billing = StoreStatus(purchase: trial, phase: .billing, renews: true, signed: start)
        _ = history.record(billing, detected: start)
        let other = StorePurchase(id: 80, original: 80, product: trial.product, type: trial.type,
                                  environment: trial.environment, date: start.addingTimeInterval(200),
                                  group: trial.group, expiration: start.addingTimeInterval(300), price: 5, renewal: false)
        #expect(history.record(other)?.kind == .started)
        let active = StoreStatus(purchase: other, phase: .active, renews: true, signed: other.date)
        #expect(history.record(active, detected: other.date).isEmpty)
        #expect(history.record(period(1))?.kind == .converted)
    }

    @Test func earlyExpirationDoesNotConsumeTheTransition() {
        var history = StoreHistory(since: start)
        let p = period(0)
        _ = history.record(p)
        let expired = StoreStatus(purchase: p, phase: .expired, renews: false, signed: start.addingTimeInterval(100))
        #expect(history.record(expired, detected: start).isEmpty)
        #expect(history.record(expired, detected: expired.signed).first?.kind == .expired)
        #expect(history.record(expired, detected: expired.signed).isEmpty)
    }

    @Test func repurchaseAfterBillingFailureIsNotRecovery() {
        var history = StoreHistory(since: start)
        let first = period(0)
        _ = history.record(first)
        let retry = StoreStatus(purchase: first, phase: .billing, renews: true, signed: start)
        _ = history.record(retry, detected: start)
        var returning = period(3)
        returning.renewal = false
        #expect(history.record(returning)?.kind == .resubscribed)
        let active = StoreStatus(purchase: returning, phase: .active, renews: true, signed: returning.date)
        #expect(history.record(active, detected: returning.date).isEmpty)
    }

    @Test func staleStatusAfterRefundIsIgnored() {
        var history = StoreHistory(since: start)
        let p = period(0)
        _ = history.record(p)
        let active = StoreStatus(purchase: p, phase: .active, renews: true, signed: start)
        _ = history.record(active, detected: start)
        var refund = p
        refund.revoked = true
        refund.refund = start.addingTimeInterval(20)
        #expect(history.record(refund)?.kind == .refund)
        let stale = StoreStatus(purchase: p, phase: .active, renews: false, signed: start.addingTimeInterval(10))
        #expect(history.record(stale, detected: start.addingTimeInterval(25)).isEmpty)
    }

    @Test func paidRenewalAfterAnExpiredTrialIsNotAConversion() {
        var history = StoreHistory(since: start)
        let trial = period(0, trial: true)
        _ = history.record(trial)
        let expired = StoreStatus(purchase: trial, phase: .expired, renews: false, signed: start.addingTimeInterval(100))
        _ = history.record(expired, detected: expired.signed)
        var returning = period(3)
        returning.renewal = false
        #expect(history.record(returning)?.kind == .resubscribed)
        #expect(history.record(period(4))?.kind == .renewed)
    }
}

extension StoreHistoryTests {
    @Test func latestStatusArrivesBeforeMissedTrialConversion() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start.addingTimeInterval(1))
        let trial = period(0, trial: true)
        try ledger.reconcile(StoreSnapshot(purchases: [trial]), detected: start)
        let last = period(3)
        #expect(ledger.needsHistory(for: last))
        let status = StoreStatus(purchase: last, phase: .active, renews: true, signed: last.date)
        let snapshot = await StoreSnapshot.update(last, status: status) {
            [period(2), last, period(1), trial]
        }
        try ledger.reconcile(snapshot, detected: last.date)
        #expect(ledger.pending.map { $0.event.kind } == [.converted, .renewed, .renewed])
        #expect(ledger.pending.first?.event.occurred == period(1).date)
        #expect(!ledger.needsHistory(for: last))
        try ledger.reconcile(snapshot, detected: last.date)
        #expect(ledger.pending.count == 3)
    }

    @Test func boundedHistoryScanContinuesWithoutRepeatingEvents() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start)
        let snapshot = StoreSnapshot(purchases: (0..<205).map { period($0) }, isFullScan: true)
        try ledger.reconcile(snapshot, detected: start)
        #expect(ledger.pending.count == 200)
        #expect(ledger.needsRescan)
        let first = Set(ledger.pending.map { $0.event.id })
        try ledger.acknowledge(200)
        #expect(ledger.needsRescan)
        try ledger.reconcile(snapshot, detected: start)
        #expect(!ledger.needsRescan)
        #expect(ledger.pending.count == 5)
        #expect(first.isDisjoint(with: ledger.pending.map { $0.event.id }))
    }

    @Test func refundEvidenceSurvivesAmbiguousRevocation() {
        var ambiguous = period(0)
        ambiguous.revoked = true
        var refund = ambiguous
        refund.refund = start.addingTimeInterval(50)
        let snapshot = StoreSnapshot(purchases: [ambiguous, refund, period(0)])
        #expect(snapshot.ordered.count == 1)
        #expect(snapshot.ordered.first?.refund == refund.refund)
    }
}

extension StoreHistoryTests {
    @Test func timeBasedExpirationWithCachedRenewalInfo() {
        var history = StoreHistory(since: start)
        let p = period(0)
        _ = history.record(p)
        let active = StoreStatus(purchase: p, phase: .active, renews: false, signed: start)
        _ = history.record(active, detected: start)
        let expired = StoreStatus(purchase: p, phase: .expired, renews: false, signed: start)
        let now = start.addingTimeInterval(101)
        #expect(history.record(expired, detected: now).first?.kind == .expired)
        #expect(history.record(active, detected: now).isEmpty)
        #expect(history.record(expired, detected: now).isEmpty)
    }

    @Test func legacyEarlyPlanChangeDoesNotConvertOrRenew() {
        var history = StoreHistory(since: start)
        let trial = period(0, trial: true)
        _ = history.record(trial)
        let upgrade = StorePurchase(id: 2, original: 1, product: "upgrade", type: trial.type,
                                    environment: trial.environment, date: start.addingTimeInterval(10),
                                    group: trial.group, expiration: start.addingTimeInterval(200), price: 10)
        #expect(history.record(upgrade)?.kind == .started)
        var next = period(2)
        next.renewal = nil
        #expect(history.record(next)?.kind == .renewed)
    }
}

extension StoreHistoryTests {
    @Test func trialPaymentWaitsForVerifiedRecoveryAcrossRestart() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start)
        let trial = period(0, trial: true)
        let payment = period(1)
        let retry = StoreStatus(purchase: payment, phase: .billing, renews: true, signed: payment.date)
        try ledger.reconcile(StoreSnapshot(purchases: [trial, payment], statuses: [retry]), detected: payment.date)
        #expect(ledger.pending.map { $0.event.kind } == [.trial, .billing])
        try ledger.acknowledge(2)

        var reopened = try StoreLedger(directory: folder, since: payment.date)
        try reopened.reconcile(StoreSnapshot(purchases: [payment]), detected: payment.date)
        #expect(reopened.pending.isEmpty)
        let recovery = StoreStatus(purchase: payment, phase: .active, renews: true,
                                   signed: payment.date.addingTimeInterval(10))
        let snapshot = StoreSnapshot(statuses: [recovery])
        try reopened.reconcile(snapshot, detected: recovery.signed)
        try reopened.reconcile(snapshot, detected: recovery.signed)
        #expect(reopened.pending.map { $0.event.kind } == [.converted, .recovered])
        #expect(reopened.pending.first?.event.occurred == payment.date)
        #expect(reopened.pending.last?.event.payload(detected: recovery.signed).value == nil)
    }

    @Test func retryForAnEndedPeriodPreservesMissedPayment() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = try StoreLedger(directory: folder, since: start)
        let paid = period(1)
        let end = try #require(paid.expiration)
        let retry = StoreStatus(purchase: paid, phase: .billing, renews: true, signed: end)
        try ledger.reconcile(StoreSnapshot(statuses: [retry]), detected: end)
        #expect(ledger.pending.map { $0.event.kind } == [.renewed, .billing])
    }
}

extension StoreHistoryTests {
    @Test func repurchaseOnExpirationBoundaryRequiresExplicitPurchase() {
        var initial = StoreHistory(since: start)
        _ = initial.record(period(0))
        var returning = initial
        var next = period(1)
        next.renewal = false
        #expect(returning.record(next)?.kind == .resubscribed)
        var legacy = initial
        next.renewal = nil
        #expect(legacy.record(next)?.kind == .renewed)
        #expect(initial.record(period(1))?.kind == .renewed)
    }
}

extension StoreHistoryTests {
    @Test func scanPriorityAndShutdown() {
        let scans = StoreScanRequests()
        for _ in 0..<100 {
            scans.request(.delayed)
            scans.request(.activation)
            scans.request(.rescan)
        }
        #expect(scans.take() == .activation)
        #expect(scans.take() == nil)
        scans.request(.delayed)
        scans.cancelChecks()
        #expect(scans.take() == nil)
        scans.request(.deadline)
        scans.cancelChecks()
        #expect(scans.take() == .deadline)
        scans.finish()
        scans.scheduleChecks(activation: true)
        #expect(scans.take() == nil)
    }

    @Test func delayedChecksSkipKnownPurchases() {
        let scans = StoreScanRequests()
        defer { scans.finish() }
        let old = period(0)
        let new = period(1)
        scans.remember(StoreSnapshot(purchases: [old], isFullScan: true))
        #expect(scans.unseen([old, new]).map(\.id) == [new.id])
        scans.remember(StoreSnapshot(purchases: [new]))
        #expect(scans.unseen([old, new]).isEmpty)
    }
}

extension StoreHistoryTests {
    @Test func hostedKeyFormats() {
        for length in [64, 96] {
            let suffix = String(repeating: "a", count: length)
            #expect(EventDelivery.isWriteKey("ntf_dev_" + suffix))
            #expect(!EventDelivery.isWriteKey("ntf_dev_" + suffix + "0"))
            #expect(!EventDelivery.isWriteKey("ntf_dev_" + suffix.uppercased()))
            #expect(!EventDelivery.isWriteKey("invalid_" + suffix))
        }
    }
}
