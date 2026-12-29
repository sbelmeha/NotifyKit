import Foundation

/// Each file is the exact body of one event, including its original ID and timestamp.
struct EventStore: Sendable {
    let directory: URL
    private var retryFile: URL { directory.appending(path: "retry") }
    private var sequence: UInt64 = 0

    init(root: URL, delivery: EventDelivery) {
        directory = root.appending(path: "NotifyKit").appending(path: delivery.storageScope)
    }

    mutating func restore() throws -> [(URL, EncodedEvent)] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        try protectDirectory()
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "event" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.compactMap { file in
            let number = file.deletingPathExtension().lastPathComponent
            guard let index = UInt64(number) else { return nil }
            sequence = max(sequence, index)
            let bytes = try Data(contentsOf: file)
            guard let event = try? EncodedEvent(restoring: bytes) else {
                // A damaged record must not block delivery of every later event.
                try manager.removeItem(at: file)
                return nil
            }
            return (file, event)
        }
    }

    mutating func append(_ event: EncodedEvent) throws -> URL {
        if sequence == 0 {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try protectDirectory()
        }
        sequence += 1
        let file = directory.appending(path: String(format: "%020llu.event", sequence))
        try event.body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return file
    }

    private func protectDirectory() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    func retryState() throws -> (deadline: Date, failures: Int)? {
        guard FileManager.default.fileExists(atPath: retryFile.path) else { return nil }
        let text = try String(contentsOf: retryFile, encoding: .utf8)
        let fields = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let seconds = Double(fields[0]), seconds.isFinite,
              seconds <= Date.distantFuture.timeIntervalSince1970 else { return nil }
        // A saved deadline still applies when the attempt count is missing.
        let failures = fields.count == 2 ? Int(fields[1]) : nil
        return (Date(timeIntervalSince1970: seconds), min(RetryPolicy.maxFailures, max(1, failures ?? 1)))
    }

    func deferDelivery(until date: Date, failures: Int) throws {
        let text = "\(date.timeIntervalSince1970)\n\(failures)"
        try text.write(to: retryFile, atomically: true, encoding: .utf8)
    }

    func clearDelay() {
        try? FileManager.default.removeItem(at: retryFile)
    }
}
