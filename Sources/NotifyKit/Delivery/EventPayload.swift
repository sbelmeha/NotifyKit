import Foundation

struct EventPayload: Encodable, Sendable {
    let id: UUID
    let timestamp: Date
    let name: String
    let title: String?
    let description: String?
    let icon: String?
    let value: Decimal?
    let unit: String?
    let userID: String?
    let properties: [String: Notify.Property]?
    let version = 1

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    func validate() throws {
        guard name.utf8.count <= 100, !EventPrivacy.containsSecret(name),
              name.range(of: #"\A[A-Za-z0-9_.-]{1,100}\z"#, options: .regularExpression) != nil,
              (1900...9999).contains(Self.calendar.component(.year, from: timestamp)),
              validText(title, limit: 200), validText(description, limit: 2_000),
              validText(icon, limit: 64), validText(userID, limit: 256),
              validText(unit, limit: 32), value?.isNaN != true else {
            throw Notify.DeliveryError.rejected(400)
        }
        guard let properties else { return }
        guard properties.count <= 50, properties.allSatisfy({
            validText($0.key, limit: 100) && !EventPrivacy.sensitiveField($0.key) && $0.value.isValid(depth: 2)
        }) else {
            throw Notify.DeliveryError.rejected(400)
        }
    }
}

private func validText(_ text: String?, limit: Int) -> Bool {
    guard let text else { return true }
    return text.unicodeScalars.prefix(limit + 1).count <= limit && !text.utf8.contains(0) && !EventPrivacy.containsSecret(text)
}

private extension Notify.Property {
    // The properties dictionary occupies the first container level.
    func isValid(depth: Int) -> Bool {
        switch self {
        case .string(let text): return validText(text, limit: 1_000)
        case .number(let number): return !number.isNaN
        case .bool: return true
        case .array(let values):
            return depth <= 3 && values.count <= 50 && values.allSatisfy { $0.isValid(depth: depth + 1) }
        }
    }
}
