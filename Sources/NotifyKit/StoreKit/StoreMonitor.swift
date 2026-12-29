import Foundation
import StoreKit
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Listeners start alongside the initial scan. Each waits for the same
/// baseline before submitting updates, including purchases made during setup.
final class StoreMonitor: Sendable {
    typealias Receive = @Sendable (StoreSnapshot) async -> Void
    let includeTesting: Bool
    private let initial: Task<Void, Never>
    private let listeners: [Task<Void, Never>]
    private typealias Submit = @Sendable (StorePurchase, StoreStatus?, StoreSnapshot.Source) async -> Void
    private let submit: Submit
    private let scans: StoreScanRequests

    init(includeTesting: Bool, needsHistory: @escaping @Sendable (StorePurchase) async -> Bool,
         receive sink: @escaping Receive) {
        self.includeTesting = includeTesting
        let scans = StoreScanRequests()
        self.scans = scans
        let checks = AccessEndChecks()
        let receive: Receive = { snapshot in
            scans.remember(snapshot)
            await sink(snapshot)
            for status in snapshot.statuses { await checks.observe(status, scans: scans) }
        }
        let submit: Submit = { p, status, source in
            guard !Task.isCancelled else { return }
            // A failed renewal can arrive as a verified transaction before
            // Status.updates. Classify it together with its renewal state.
            var current = status
            if current == nil, let group = p.group, !p.revoked, !p.upgraded {
                let statuses = try? await Product.SubscriptionInfo.status(for: group)
                current = statuses?.compactMap { StoreStatus($0, includeTesting: includeTesting) }
                    .first { $0.purchase.key == p.key }
            }
            var snapshot = await StoreSnapshot.update(p, status: current) {
                guard await needsHistory(p) else { return [] }
                return await StoreSnapshot.predecessors(of: p)
            }
            snapshot.source = source
            if !Task.isCancelled { await receive(snapshot) }
        }
        self.submit = submit
        let baseline = Task.detached {
            // Persist the enablement boundary before StoreKit can suspend on a lookup.
            await receive(StoreSnapshot())
            guard !Task.isCancelled else { return }
            var snapshot = await StoreSnapshot.current(includeTesting: includeTesting)
            snapshot.source = .launch
            guard !Task.isCancelled else { return }
            await receive(snapshot)
        }
        initial = baseline
        scans.scheduleChecks()
        #if canImport(UIKit)
        let active = UIApplication.didBecomeActiveNotification
        let inactive = UIApplication.willResignActiveNotification
        #elseif canImport(AppKit)
        let active = NSApplication.didBecomeActiveNotification
        let inactive = NSApplication.willResignActiveNotification
        #endif
        scans.observe(active: active, inactive: inactive)
        listeners = [
            Task.detached {
                for await result in Transaction.updates {
                    guard !Task.isCancelled else { break }
                    guard let p = StorePurchase(result, includeTesting: includeTesting) else { continue }
                    await baseline.value
                    if !Task.isCancelled { await submit(p, nil, .transaction) }
                }
            },
            Task.detached {
                for await status in Product.SubscriptionInfo.Status.updates {
                    guard !Task.isCancelled else { break }
                    guard let s = StoreStatus(status, includeTesting: includeTesting) else { continue }
                    await baseline.value
                    if !Task.isCancelled { await submit(s.purchase, s, .status) }
                }
            },
            Task.detached {
                await baseline.value
                for await _ in scans.requests {
                    guard !Task.isCancelled else { return }
                    guard let source = scans.take() else { continue }
                    if source == .delayed {
                        let candidates = await StoreSnapshot.recent(includeTesting: includeTesting)
                        guard !Task.isCancelled else { return }
                        let unseen = scans.unseen(candidates)
                        if unseen.isEmpty { await receive(StoreSnapshot(source: .delayed)) }
                        for p in unseen { await submit(p, nil, .delayed) }
                    } else {
                        var snapshot = await StoreSnapshot.current(includeTesting: includeTesting)
                        snapshot.source = source
                        if !Task.isCancelled { await receive(snapshot) }
                    }
                }
            }
        ]
    }

    func forward(_ result: VerificationResult<Transaction>) async {
        guard let p = StorePurchase(result, includeTesting: includeTesting) else { return }
        await initial.value
        guard !initial.isCancelled else { return }
        await submit(p, nil, .forwarded)
    }

    func requestScan() { scans.request(.rescan) }

    func stop() {
        scans.finish()
        initial.cancel()
        listeners.forEach { $0.cancel() }
    }

    deinit { stop() }
}

/// StoreKit can wait for the next status query before publishing expiration.
/// A deadline requests one verification scan. It never grants or revokes access.
private actor AccessEndChecks {
    private var checks: [String: (signed: Date, task: Task<Void, Never>)] = [:]

    func observe(_ status: StoreStatus, scans: StoreScanRequests) {
        let key = status.purchase.chain
        if let current = checks[key] {
            guard current.signed <= status.signed else { return }
            current.task.cancel()
            checks[key] = nil
        }

        let end: Date?
        switch status.phase {
        case .active where !status.renews: end = status.purchase.expiration
        case .billing: end = status.graceEnd
        default: return
        }
        guard let end, end > .now, !status.purchase.upgraded, !status.purchase.revoked else { return }
        let task = Task {
            // Leave a small margin for StoreKit to advance its cached state.
            try? await Task.sleep(for: .seconds(end.timeIntervalSinceNow + 1))
            if !Task.isCancelled { scans.request(.deadline) }
        }
        checks[key] = (status.signed, task)
    }

    deinit {
        for check in checks.values { check.task.cancel() }
    }
}

/// Full scans take priority over the short burst of entitlement checks. The
/// notification callbacks only update scheduling state, never read StoreKit.
final class StoreScanRequests: Sendable {
    private struct State {
        var pending: StoreSnapshot.Source?
        var timer: Task<Void, Never>?
        var observers: [NSObjectProtocol] = []
        var known = Set<String>()
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var requests: AsyncStream<Void> { stream.stream }

    func observe(active: Notification.Name, inactive: Notification.Name) {
        let center = NotificationCenter.default
        let start = center.addObserver(forName: active, object: nil, queue: nil) { [weak self] _ in
            self?.scheduleChecks(activation: true)
        }
        let pause = center.addObserver(forName: inactive, object: nil, queue: nil) { [weak self] _ in
            self?.cancelChecks()
        }
        state.withLockUnchecked { $0.observers = [start, pause] }
    }

    func request(_ source: StoreSnapshot.Source) {
        state.withLock {
            guard !$0.stopped, !Task.isCancelled else { return }
            if $0.pending == nil || $0.pending == .delayed { $0.pending = source }
            stream.continuation.yield(())
        }
    }

    func take() -> StoreSnapshot.Source? {
        state.withLock { state in
            defer { state.pending = nil }
            return state.pending
        }
    }

    func scheduleChecks(activation: Bool = false) {
        state.withLock { state in
            guard !state.stopped else { return }
            state.timer?.cancel()
            state.timer = Task.detached { [weak self] in
                let start = ContinuousClock.now
                for seconds in [1, 3, 8] {
                    do { try await Task.sleep(until: start + .seconds(seconds), clock: .continuous) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    self?.request(.delayed)
                }
            }
        }
        if activation { request(.activation) }
    }

    func cancelChecks() {
        state.withLock {
            $0.timer?.cancel()
            $0.timer = nil
            if $0.pending == .delayed { $0.pending = nil }
        }
    }

    func remember(_ snapshot: StoreSnapshot) {
        // Only a cache for the short checks. The durable ledger owns deduplication.
        let keys = snapshot.purchases.suffix(256).filter { !$0.revoked }.map(\.key)
            + snapshot.statuses.suffix(256).map { $0.purchase.key }
        state.withLock {
            if snapshot.isFullScan || $0.known.count + keys.count > 512 { $0.known.removeAll() }
            $0.known.formUnion(keys)
        }
    }

    func unseen(_ candidates: [StorePurchase]) -> [StorePurchase] {
        let known = state.withLock { $0.known }
        return candidates.filter { !known.contains($0.key) }
    }

    func finish() {
        let observers = state.withLockUnchecked { state in
            state.stopped = true
            state.timer?.cancel()
            state.pending = nil
            defer { state.observers = [] }
            return state.observers
        }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        stream.continuation.finish()
    }
}
