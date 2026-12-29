import CryptoKit
import Foundation

extension EventDelivery {
    // Preserve the original queue directory name across SDK upgrades.
    var storageScope: String {
        let identity = baseURL.absoluteString + "\n" + projectKey
        let digest = SHA256.hash(data: Data(identity.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isWriteKey(_ key: String) -> Bool {
        guard key.hasPrefix("ntf_dev_"), [72, 104].contains(key.utf8.count) else { return false }
        return key.utf8.dropFirst(8).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // New keys carry the compact project UUID before their 64-digit secret.
    // This is a local namespace only. The server authorizes the entire key.
    var embeddedProject: String? {
        guard projectKey.utf8.count == 104, Self.isWriteKey(projectKey) else { return nil }
        let digits = projectKey.utf8.dropFirst(8)
        return String(decoding: digits.prefix(32), as: UTF8.self)
    }

    private var legacyKey: String { "NotifyKit.anonymousUser." + storageScope }
    private var mappingKey: String { "NotifyKit.project." + storageScope }

    private func projectKeyForIdentity(_ project: String) -> String {
        let digest = SHA256.hash(data: Data((baseURL.absoluteString + "\n" + project).utf8))
        return "NotifyKit.anonymousProject." + Data(digest).base64EncodedString()
    }

    private func anonymousKey(_ defaults: UserDefaults) -> String {
        guard let project = embeddedProject ?? defaults.string(forKey: mappingKey) else { return legacyKey }
        return projectKeyForIdentity(project)
    }

    // Only a verified receipt can establish the project for an older opaque key.
    @MainActor
    func rememberProject(_ id: UUID, defaults: UserDefaults = .standard) {
        guard embeddedProject == nil, defaults.string(forKey: mappingKey) == nil else { return }
        let project = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let key = projectKeyForIdentity(project)
        if defaults.string(forKey: key) == nil, let saved = defaults.string(forKey: legacyKey),
           UUID(uuidString: saved) != nil {
            defaults.set(saved, forKey: key)
        }
        defaults.set(project, forKey: mappingKey)
        defaults.removeObject(forKey: legacyKey)
    }

    @MainActor
    func anonymousUserID(defaults: UserDefaults = .standard) throws -> String {
        try validateEndpoint()
        let key = anonymousKey(defaults)
        if let saved = defaults.string(forKey: key), UUID(uuidString: saved) != nil {
            return saved
        }
        let id = UUID().uuidString
        defaults.set(id, forKey: key)
        return id
    }

    @MainActor
    func forgetAnonymousUserID(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: anonymousKey(defaults))
    }
}
