import CryptoKit
import Foundation

struct StoreEvent: Codable, Sendable {
    enum Kind: String, Codable {
        case trial = "trial_started", converted = "trial_converted", trialCancelled = "trial_cancelled"
        case started = "subscription_started", renewed = "subscription_renewed"
        case cancelled = "subscription_cancelled", reactivated = "subscription_reactivated"
        case resubscribed = "subscription_resubscribed", expired = "subscription_expired"
        case billing = "subscription_billing_issue", recovered = "subscription_billing_recovered"
        case purchase = "purchase_completed", refund = "purchase_refunded"
    }

    let kind: Kind
    var purchase: StorePurchase
    let occurred: Date?
    var userID: String?
    var renews: Bool?
    let revision: Date?

    init(_ kind: Kind, _ purchase: StorePurchase, _ occurred: Date?,
         renews: Bool? = nil, revision: Date? = nil) {
        self.kind = kind
        self.purchase = purchase
        self.occurred = occurred
        self.renews = renews
        self.revision = revision
    }

    var id: UUID {
        // Different interpretations of the same sale must still share one receipt.
        var key = "storekit:" + purchase.key
        if kind == .refund || kind == .expired { key += ":" + kind.rawValue }
        else if let revision { key += ":\(kind.rawValue):\(Int64((revision.timeIntervalSince1970 * 1000).rounded()))" }
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

extension StoreEvent.Kind {
    var presentation: (String, String) {
        switch self {
        case .trial: return ("🎁", "Free trial started")
        case .converted: return ("💰", "Trial converted")
        case .trialCancelled: return ("😢", "Trial cancelled")
        case .started: return ("🎉", "Subscription started")
        case .renewed: return ("🔄", "Subscription renewed")
        case .cancelled: return ("📉", "Subscription cancelled")
        case .reactivated: return ("🎉", "Subscription reactivated")
        case .resubscribed: return ("🎉", "Subscribed again")
        case .expired: return ("⌛", "Subscription expired")
        case .billing: return ("⚠️", "Billing issue")
        case .recovered: return ("✅", "Billing recovered")
        case .purchase: return ("💳", "Purchase completed")
        case .refund: return ("↩️", "Purchase refunded")
        }
    }
}

extension StoreEvent {
    func payload(detected: Date) -> EventPayload {
        let p = purchase
        var properties: [String: Notify.Property] = [
            "product_id": .string(p.product), "product_type": .string(p.type),
            "environment": .string(p.environment), "transaction_id": .string(String(p.id)),
            "original_transaction_id": .string(String(p.original)),
            "purchase_date": .string(p.date.ISO8601Format()), "detected_at": .string(detected.ISO8601Format())
        ]
        properties["occurred_at"] = occurred.map { .string($0.ISO8601Format()) }
        properties["expiration_date"] = p.expiration.map { .string($0.ISO8601Format()) }
        properties["subscription_group_id"] = p.group.map(Notify.Property.string)
        properties["product_name"] = p.name.map(Notify.Property.string)
        properties["subscription_period"] = p.period.map(Notify.Property.string)
        properties["offer_type"] = p.offer.map(Notify.Property.string)
        properties["offer_payment_mode"] = p.mode.map(Notify.Property.string)
        properties["offer_period"] = p.offerPeriod.map(Notify.Property.string)
        properties["price"] = p.price.map(Notify.Property.number)
        properties["currency"] = p.currency.map(Notify.Property.string)
        properties["auto_renew"] = renews.map(Notify.Property.bool)

        var details = [p.name ?? p.product]
        var amount: Decimal?
        switch kind {
        case .started, .renewed, .resubscribed, .converted, .purchase:
            amount = p.price
            if let amount, let currency = p.currency { details.append(amount.formatted(.currency(code: currency))) }
        case .cancelled:
            if let date = p.expiration { details.append("Access until " + date.formatted(date: .long, time: .omitted)) }
        case .trial:
            if let period = p.offerPeriod { details.append(period + " free trial") }
        default: break
        }
        let (icon, title) = kind.presentation
        return EventPayload(id: id, timestamp: occurred ?? detected, name: kind.rawValue, title: title,
                            description: details.joined(separator: " · "), icon: icon, value: amount,
                            unit: amount == nil ? nil : p.currency, userID: userID, properties: properties)
    }
}
