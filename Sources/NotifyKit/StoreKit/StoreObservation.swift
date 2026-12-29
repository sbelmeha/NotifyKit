import Foundation
import StoreKit

extension StorePurchase {
    static func accepts(_ environment: AppStore.Environment, includeTesting: Bool) -> Bool {
        includeTesting || environment == .production
    }

    init?(_ result: VerificationResult<Transaction>, includeTesting: Bool) {
        guard case .verified(let t) = result, t.ownershipType == .purchased,
              Self.accepts(t.environment, includeTesting: includeTesting),
              t.productType == .consumable || t.productType == .nonConsumable ||
              (t.productType == .autoRenewable && t.subscriptionGroupID != nil) else { return nil }
        self.init(id: t.id, original: t.originalID, product: t.productID, type: t.productType.rawValue,
                  environment: t.environment.rawValue, date: t.purchaseDate, group: t.subscriptionGroupID,
                  expiration: t.expirationDate, price: t.price, currency: t.currency?.identifier)
        if t.environment == .xcode { xcodeOriginalDate = t.originalPurchaseDate }
        upgraded = t.isUpgraded
        if #available(iOS 17, macOS 14, *) {
            renewal = t.reason == .renewal
        } else { renewal = t.reasonStringRepresentation == "RENEWAL" ? true : nil }

        let offerType: Transaction.OfferType?
        if #available(iOS 17.2, macOS 14.2, *) {
            offerType = t.offer?.type
            mode = t.offer?.paymentMode?.rawValue
        } else {
            offerType = t.offerType
            mode = t.offerPaymentModeStringRepresentation
        }
        switch offerType {
        case .introductory: offer = "introductory"
        case .promotional: offer = "promotional"
        case .code: offer = "code"
        default: offer = offerType.map { String($0.rawValue) }
        }
        if #available(iOS 18.4, macOS 15.4, *) {
            offerPeriod = t.offer?.period?.label
        } else { offerPeriod = t.offerPeriodStringRepresentation }

        revoked = t.revocationDate != nil
        if #available(iOS 26.4, macOS 26.4, *) {
            if t.revocationType == .fullRefund || t.revocationType == .proratedRefund { refund = t.revocationDate }
        } else if let type = t.revocationTypeStringRepresentation,
                  ["REFUND_FULL", "REFUND_PRORATED"].contains(type) {
            refund = t.revocationDate
        }
    }
}

extension Product.SubscriptionPeriod {
    var label: String {
        let name: String
        switch unit {
        case .day: name = "day"
        case .week: name = "week"
        case .month: name = "month"
        case .year: name = "year"
        @unknown default: return String(value)
        }
        return "\(value)-\(name)"
    }
}

extension StoreStatus {
    init?(_ status: Product.SubscriptionInfo.Status, includeTesting: Bool) {
        guard let purchase = StorePurchase(status.transaction, includeTesting: includeTesting),
              case .verified(let info) = status.renewalInfo, info.originalTransactionID == purchase.original else { return nil }
        let phase: Phase
        switch status.state {
        case .subscribed: phase = .active
        case .expired: phase = .expired
        case .inGracePeriod, .inBillingRetryPeriod: phase = .billing
        case .revoked: phase = .revoked
        default: return nil
        }
        self.init(purchase: purchase, phase: phase, renews: info.willAutoRenew,
                  signed: info.signedDate, graceEnd: info.gracePeriodExpirationDate)
    }
}

struct StoreSnapshot: Sendable {
    enum Source: String, Sendable {
        case setup, launch, activation, delayed, transaction, status, forwarded, deadline, rescan
    }

    var source: Source = .setup
    var purchases: [StorePurchase] = []
    var statuses: [StoreStatus] = []
    var isFullScan = false

    // A status listener can see the last renewal before the foreground scan
    // gets the first paid period. Reconcile its predecessors in the same write.
    static func update(_ p: StorePurchase, status: StoreStatus? = nil,
                       history: () async -> [StorePurchase]) async -> Self {
        var snapshot = Self(purchases: [p], statuses: status.map { [$0] } ?? [])
        if p.group != nil, !p.revoked, p.id != p.original {
            let earlier = await history()
            snapshot.purchases += earlier.filter { $0.chain == p.chain && $0.date < p.date }
        }
        return snapshot
    }

    static func predecessors(of p: StorePurchase) async -> [StorePurchase] {
        var purchases = [StorePurchase]()
        for await result in Transaction.all {
            if Task.isCancelled { break }
            guard case .verified(let t) = result, t.originalID == p.original, t.purchaseDate < p.date,
                  t.environment.rawValue == p.environment,
                  let prior = StorePurchase(result, includeTesting: true) else { continue }
            purchases.append(prior)
        }
        return purchases
    }

    // These finite local sequences avoid replaying all expired subscriptions
    // and requesting group status on every delayed check.
    static func recent(includeTesting: Bool) async -> [StorePurchase] {
        var snapshot = Self()
        for sequence in [Transaction.currentEntitlements, Transaction.unfinished] {
            for await result in sequence {
                if Task.isCancelled { return [] }
                if let p = StorePurchase(result, includeTesting: includeTesting) { snapshot.purchases.append(p) }
            }
        }
        return snapshot.ordered
    }

    static func current(includeTesting: Bool) async -> Self {
        var snapshot = Self(isFullScan: true)
        for await result in Transaction.all {
            if Task.isCancelled { return snapshot }
            if let p = StorePurchase(result, includeTesting: includeTesting) { snapshot.purchases.append(p) }
        }
        for await result in Transaction.currentEntitlements {
            if let p = StorePurchase(result, includeTesting: includeTesting) { snapshot.purchases.append(p) }
        }
        for group in Set(snapshot.purchases.compactMap(\.group)) {
            if Task.isCancelled { return snapshot }
            let statuses = try? await Product.SubscriptionInfo.status(for: group)
            snapshot.statuses += (statuses ?? []).compactMap { StoreStatus($0, includeTesting: includeTesting) }
        }
        return snapshot
    }

    var ordered: [StorePurchase] {
        var unique = [String: StorePurchase]()
        for purchase in purchases + statuses.map(\.purchase) {
            if let existing = unique[purchase.key] {
                // A stale entitlement/status must not erase a known refund or upgrade.
                if existing.refund != nil || (existing.revoked && !purchase.revoked) { continue }
                if existing.upgraded && !purchase.revoked { continue }
            }
            unique[purchase.key] = purchase
        }
        return unique.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }
}

/// Only request display metadata for newly detected events. StoreKit's
/// current catalog price cannot tell us what the customer actually paid.
actor StoreCatalog {
    private var products: [String: Product] = [:]

    func enrich(_ events: [StoreEvent]) async -> [StoreEvent] {
        let missing = Set(events.map(\.purchase.product)).subtracting(products.keys)
        if !missing.isEmpty, let result = try? await Product.products(for: missing) {
            if products.count + result.count > 128 { products.removeAll() }
            for product in result.prefix(128) { products[product.id] = product }
        }
        return events.map { event in
            var enriched = event
            if let product = products[event.purchase.product] {
                enriched.purchase.name = product.displayName
                enriched.purchase.period = product.subscription?.subscriptionPeriod.label
            }
            return enriched
        }
    }
}
