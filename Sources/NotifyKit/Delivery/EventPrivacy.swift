import Foundation

// Keep these narrow checks aligned with NotifyServer's internal/credentials.
// They catch common mistakes, not arbitrary personal data in free text.
enum EventPrivacy {
    private static let credential = try! NSRegularExpression(
        pattern: #"ntf_(dev|session)_[a-f0-9]{64}|-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----|\bbearer[ \t]+[a-z0-9._~+/-]{16,}"#,
        options: .caseInsensitive
    )

    static func containsSecret(_ text: String) -> Bool {
        guard text.utf8.count >= 23 else { return false }
        return credential.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func sensitiveField(_ key: String) -> Bool {
        switch key.lowercased().filter({ !"_-. ".contains($0) }) {
        case "password", "passwd", "authorization", "proxyauthorization", "cookie", "setcookie",
             "accesstoken", "refreshtoken", "identitytoken", "idtoken", "sessiontoken", "apikey",
             "writekey", "privatekey", "clientsecret", "pushtoken", "devicetoken":
            return true
        default:
            return false
        }
    }
}
