import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension URLRequest {
    mutating func includeAppVersion(_ version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
        guard let version, version.wholeMatch(of: #/[0-9]{1,10}(\.[0-9]{1,10}){0,2}/#) != nil else { return }
        setValue(version, forHTTPHeaderField: "Notify-App-Version")
    }
}

extension EventDelivery {
    private var installationKey: String {
        let scope = SHA256.hash(data: Data((baseURL.absoluteString + "|" + projectKey).utf8))
        return "NotifyKit.installation." + Data(scope).base64EncodedString()
    }

    func installationID(defaults: UserDefaults = .standard) -> UUID {
        let key = installationKey
        let id: UUID
        if let saved = defaults.string(forKey: key), let existing = UUID(uuidString: saved) {
            id = existing
        } else {
            id = UUID()
            // Upgrades already have an installation ID and must not look new.
            defaults.set(id.uuidString, forKey: key + ".firstPending")
            defaults.set(id.uuidString, forKey: key)
        }
        return id
    }

    func forgetInstallation(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: installationKey)
        defaults.removeObject(forKey: installationKey + ".firstPending")
    }

    func heartbeat(defaults: UserDefaults = .standard) throws -> URLRequest {
        try validateEndpoint()
        let key = installationKey
        let id = installationID(defaults: defaults)
        var request = URLRequest(url: baseURL.appending(path: "v1/presence"), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.includeAppVersion()
        if defaults.string(forKey: key + ".firstPending") == id.uuidString {
            request.setValue("1", forHTTPHeaderField: "Notify-First-Seen")
        }
        request.setValue("Bearer " + projectKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["installation_id": id.uuidString])
        return request
    }

    func acknowledgePresence(_ response: HTTPURLResponse, request: inout URLRequest, defaults: UserDefaults = .standard) {
        guard response.statusCode == 204,
              request.value(forHTTPHeaderField: "Notify-First-Seen") == "1" else { return }
        defaults.removeObject(forKey: installationKey + ".firstPending")
        request.setValue(nil, forHTTPHeaderField: "Notify-First-Seen")
    }
}

@MainActor
final class PresenceTracker: NSObject {
    static let heartbeatInterval: Duration = .seconds(300)
    let delivery: EventDelivery
    private var stopped = false

    var activityID: String? {
        stopped ? nil : delivery.installationID().uuidString
    }

    private(set) var task: Task<Void, Never>?

    init(delivery: EventDelivery) {
        self.delivery = delivery
        super.init()
        let center = NotificationCenter.default
        #if canImport(UIKit)
        center.addObserver(self, selector: #selector(start), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
        if UIApplication.shared.applicationState == .active { start() }
        #elseif canImport(AppKit)
        center.addObserver(self, selector: #selector(start), name: NSApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(pause), name: NSApplication.willResignActiveNotification, object: nil)
        if NSApp?.isActive == true { start() }
        #endif
    }

    @objc func start() {
        guard !stopped, task == nil, let request = try? delivery.heartbeat() else { return }
        task = Task { [weak self, delivery] in
            var request = request
            while !Task.isCancelled {
                let next = ContinuousClock.now.advanced(by: Self.heartbeatInterval)
                // A failed ping is disposable. Never replay it through the event queue.
                let response = try? await EventDelivery.upload(request).1 as? HTTPURLResponse
                if response?.rejectsProjectKey == true {
                    if let self { await Notify.rejectKey(from: self) }
                    return
                }
                if let response { delivery.acknowledgePresence(response, request: &request) }
                var deadline = next
                if let header = response?.value(forHTTPHeaderField: "Retry-After") {
                    let seconds = RetryPolicy.delay(failures: 1, retryAfter: header)
                    deadline = max(next, .now.advanced(by: .seconds(seconds)))
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
            }
        }
    }

    @objc func pause() {
        task?.cancel()
        task = nil
    }

    func stop() {
        stopped = true
        NotificationCenter.default.removeObserver(self)
        pause()
    }
}
