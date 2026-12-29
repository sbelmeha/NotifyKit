import Foundation

/// Only verified, purchased (never shared) transactions enter the history.
struct StorePurchase: Codable, Sendable {
    let id: UInt64
    let original: UInt64
    let product: String
    let type: String
    let environment: String
    let date: Date
    var group: String?
    var expiration: Date?
    var price: Decimal?
    var currency: String?
    var offer: String?
    var mode: String?
    var offerPeriod: String?
    var renewal: Bool?
    var refund: Date?
    var revoked = false
    var upgraded = false
    var name: String?
    var period: String?

    // Xcode restarts transaction numbering at zero when its test history is
    // cleared. Keep production and sandbox receipt identities unchanged.
    var xcodeOriginalDate: Date?

    private func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    var key: String {
        let base = "\(environment):\(id)"
        return xcodeOriginalDate == nil ? base : "\(base):\(milliseconds(date)):\(product)"
    }
    // A group can have independent purchases from different App Store accounts.
    var chain: String {
        let base = "\(environment):original:\(original)"
        guard let xcodeOriginalDate else { return base }
        return "\(base):\(milliseconds(xcodeOriginalDate))"
    }
    var trial: Bool { offer == "introductory" && mode == "FREE_TRIAL" }
    var free: Bool { mode == "FREE_TRIAL" || price == 0 }
}

struct StoreStatus: Sendable {
    enum Phase: String, Codable { case active, billing, expired, revoked }
    var purchase: StorePurchase
    let phase: Phase
    let renews: Bool
    let signed: Date
    var graceEnd: Date?
}

struct StoreHistory: Codable {
    private struct Period: Codable {
        let id: UInt64
        let original: UInt64
        let product: String?
        let date: Date
        var end: Date?
        var pendingPayment: StoreEvent.Kind?
        let awaitingConversion: Bool
        var upgraded: Bool
        var revoked: Bool?
    }

    private struct Renewal: Codable {
        let signed: Date
        let transaction: UInt64
        let renews: Bool
        let phase: StoreStatus.Phase
        let graceEnd: Date?
    }

    let since: Date
    private var latest: [String: Period] = [:]
    private var states: [String: Renewal] = [:]
    private var purchases: [String: Date] = [:]
    private var refunds: [String: Date] = [:]
    private var floor: Date

    init(since: Date) {
        self.since = since
        floor = since
    }

    func needsHistory(for p: StorePurchase) -> Bool {
        guard purchases[p.key] == nil, p.date >= floor else { return false }
        guard let prior = latest[p.chain] else { return true }
        // A repurchase can expose a revised end date for the previous period.
        return prior.id != p.id && (p.renewal == false || (prior.end ?? prior.date) < p.date)
    }

    // Retain a sliding window for late arrivals. Older restores stay silent.
    mutating func compact() {
        guard purchases.count + refunds.count > 4096 else { return }
        let dates = (Array(purchases.values) + Array(refunds.values)).sorted()
        floor = dates[dates.count - 2048]
        purchases = purchases.filter { $0.value >= floor }
        refunds = refunds.filter { $0.value >= floor }
    }

    // Earlier checkpoints keyed the last period by group. Only its own
    // original transaction may inherit that period and renewal state.
    private mutating func restoreChain(_ p: StorePurchase) {
        guard let group = p.group else { return }
        let key = "\(p.environment):\(group)"
        guard let period = latest[key], period.original == p.original else { return }
        latest[key] = nil
        latest[p.chain] = period
        if states[key]?.transaction == period.id { states[p.chain] = states[key] }
        states[key] = nil
    }

    mutating func record(_ p: StorePurchase, billing: Bool = false) -> StoreEvent? {
        restoreChain(p)
        if latest[p.chain]?.id == p.id, let end = p.expiration {
            latest[p.chain]?.end = end
        }
        if (p.revoked || p.upgraded), latest[p.chain]?.id == p.id {
            // A later stale copy of this period must not reopen access.
            states[p.chain] = nil
            if p.revoked { latest[p.chain]?.revoked = true }
            else { latest[p.chain]?.upgraded = true }
        }
        if p.revoked {
            guard let date = p.refund, date >= floor, refunds[p.key] == nil else { return nil }
            refunds[p.key] = date
            return StoreEvent(.refund, p, date)
        }
        guard refunds[p.key] == nil, purchases[p.key] == nil else { return nil }
        let report = p.date >= floor
        if report { purchases[p.key] = p.date }
        guard p.group != nil else { return report ? StoreEvent(.purchase, p, p.date) : nil }

        let previous = latest[p.chain]
        if let previous, previous.id == p.id { return nil }
        if let previous, previous.date > p.date {
            // A live status update can precede older renewals from the next history scan.
            guard report else { return nil }
            if p.trial { return StoreEvent(.trial, p, p.date) }
            guard !p.free else { return nil }
            return StoreEvent(p.renewal == true ? .renewed : .started, p, p.date)
        }
        // A shortened period and an immediate repurchase can share a millisecond.
        // An ordinary renewal or a plan change can also land at that boundary.
        let returning = previous?.end.map { end in
            guard previous?.upgraded != true, p.renewal != true else { return false }
            return end < p.date || (end == p.date && p.renewal == false && previous?.product == p.product)
        } ?? false
        let earlySwitch = p.renewal == nil && previous?.end.map { p.date < $0 } == true
        let renewal = p.renewal ?? (!earlySwitch && (previous != nil || p.original != p.id))
        let converting = previous?.awaitingConversion == true && previous?.revoked != true && !returning && renewal
        latest[p.chain] = Period(id: p.id, original: p.original, product: p.product, date: p.date, end: p.expiration,
                                 awaitingConversion: p.trial || (converting && p.free), upgraded: p.upgraded)
        guard report else { return nil }
        if p.trial { return StoreEvent(.trial, p, p.date) }
        guard !p.free else { return nil }
        if returning { return StoreEvent(.resubscribed, p, p.date) }
        let kind: StoreEvent.Kind = converting ? .converted : (renewal ? .renewed : .started)
        if renewal && billing {
            latest[p.chain]?.pendingPayment = kind
            return nil
        }
        return StoreEvent(kind, p, p.date)
    }

    mutating func record(_ status: StoreStatus, detected: Date) -> [StoreEvent] {
        let p = status.purchase
        let old = states[p.chain]
        guard let period = latest[p.chain], period.id == p.id, !period.upgraded, period.revoked != true,
              !p.revoked, !p.upgraded, refunds[p.key] == nil else { return [] }
        if let old {
            guard status.signed >= old.signed else { return [] }
            // The clock can move a cached status to expired without a new signature.
            if status.signed == old.signed && status.phase != .expired { return [] }
            if old.transaction == p.id && old.phase == .expired && p.expiration == period.end { return [] }
        }
        // Retry can outlast grace. Later renewal info may omit the date access ended.
        let priorGrace = old?.transaction == p.id && old?.phase == .billing ? old?.graceEnd : nil
        let graceEnd = status.graceEnd ?? priorGrace
        let expiration = p.expiration.map { max($0, graceEnd ?? $0) }
        // Do not consume the revision until the device clock reaches the verified end.
        if status.phase == .expired, expiration.map({ $0 <= detected }) != true { return [] }
        states[p.chain] = Renewal(signed: status.signed, transaction: p.id, renews: status.renews,
                                  phase: status.phase, graceEnd: graceEnd)
        func event(_ kind: StoreEvent.Kind, _ date: Date? = nil) -> StoreEvent {
            StoreEvent(kind, p, date, renews: status.renews, revision: status.signed)
        }
        switch status.phase {
        case .expired:
            guard old?.phase != .expired || old?.transaction != p.id,
                  let expired = expiration, expired >= since else { return [] }
            return [event(.expired, expired)]
        case .billing:
            guard old?.phase != .billing, old != nil || p.date >= since else { return [] }
            return [event(.billing)]
        case .active:
            guard let old else { return [] }
            guard old.transaction == p.id || p.renewal == true else { return [] }
            if old.phase == .billing {
                if let kind = period.pendingPayment, old.transaction == p.id {
                    latest[p.chain]?.pendingPayment = nil
                    let paid = StoreEvent(kind, p, p.date, renews: status.renews)
                    return [paid, event(.recovered)]
                }
                return [event(.recovered)]
            }
            guard old.phase == .active, old.renews != status.renews else { return [] }
            if status.renews { return [event(.reactivated)] }
            return [event(p.trial ? .trialCancelled : .cancelled)]
        case .revoked: return []
        }
    }
}
