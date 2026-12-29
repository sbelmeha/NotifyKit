import Foundation

extension Notify {
    public enum Property: Encodable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
                          ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral {
        case string(String), number(Decimal), bool(Bool), array([Property])

        public init(stringLiteral value: String) { self = .string(value) }
        public init(integerLiteral value: Int) { self = .number(Decimal(value)) }
        public init(floatLiteral value: Double) {
            self = .number(Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) ?? .nan)
        }
        public init(booleanLiteral value: Bool) { self = .bool(value) }
        public init(arrayLiteral elements: Property...) { self = .array(elements) }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .bool(let value): try container.encode(value)
            case .array(let value): try container.encode(value)
            }
        }
    }
}
