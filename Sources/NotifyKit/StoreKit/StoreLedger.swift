import Foundation

/// Accessed by a single destination's writer. Advance the checkpoint only
/// after the corresponding records are durable. Crash replays keep their UUIDs.
struct StoreLedger {
    private static let capacity = 200
    private let file: URL
    struct Identity: Sendable {
        let userID: String
        let since: Date
    }

    struct Record: Codable, Sendable {
        let event: StoreEvent
        let detected: Date
    }

    private struct Checkpoint: Codable {
        var history: StoreHistory
        var pending: [Record] = []
    }

    private var checkpoint: Checkpoint
    private(set) var needsRescan = false
    var pending: [Record] { checkpoint.pending }

    func needsHistory(for p: StorePurchase) -> Bool {
        checkpoint.history.needsHistory(for: p)
    }

    init(directory: URL, since: Date) throws {
        file = directory.appending(path: "storekit.json")
        do {
            checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            checkpoint = Checkpoint(history: StoreHistory(since: since))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try save(checkpoint)
        }
    }

    private func save(_ value: Checkpoint) throws {
        try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    mutating func reconcile(_ snapshot: StoreSnapshot, detected: Date, identity: Identity? = nil) throws {
        var next = checkpoint
        var truncated = false
        let statuses = snapshot.statuses.sorted { $0.signed < $1.signed }
        for p in snapshot.ordered {
            guard next.pending.count < Self.capacity else {
                truncated = true
                break
            }
            let status = statuses.last { $0.purchase.key == p.key }
            // A retry can reference either the last paid period (already ended)
            // or an unpaid renewal with a new expiration in the future.
            let unpaid = status?.phase == .billing && p.expiration.map { $0 > detected } == true
            if var event = next.history.record(p, billing: unpaid) {
                // Capture before enrichment or retry. History and lifecycle changes can belong to a different user.
                if let identity, p.date >= identity.since, p.renewal != true,
                   [.trial, .started, .resubscribed, .purchase].contains(event.kind) {
                    event.userID = identity.userID
                }
                event.renews = status?.renews
                next.pending.append(Record(event: event, detected: detected))
            }
        }
        for status in statuses {
            // Recovery may also confirm one previously deferred payment.
            guard Self.capacity - next.pending.count >= 2 else {
                truncated = true
                break
            }
            for event in next.history.record(status, detected: detected) {
                next.pending.append(Record(event: event, detected: detected))
            }
        }
        next.history.compact()
        try save(next)
        checkpoint = next
        needsRescan = truncated || (needsRescan && !snapshot.isFullScan)
    }

    mutating func acknowledge(_ count: Int) throws {
        var next = checkpoint
        next.pending.removeFirst(count)
        try save(next)
        checkpoint = next
    }
}
