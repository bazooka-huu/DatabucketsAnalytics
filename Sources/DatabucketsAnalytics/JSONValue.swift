import Foundation

/// Value types snapshot event input at submission, including nested arrays and objects.
public indirect enum JSONValue: Equatable, Codable, Sendable {
    case null, bool(Bool), integer(Int64), double(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        // Recovery must enforce the same depth bound as capture before recursing.
        // Foundation's JSON syntax limit alone can exceed a worker thread's stack.
        guard decoder.codingPath.count <= 32 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "JSON depth exceeded"))
        }
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    var string: String? { if case .string(let v) = self { return v }; return nil }
    var integer: Int64? { if case .integer(let v) = self { return v }; return nil }
    var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
}

extension JSONValue: ExpressibleByNilLiteral { public init(nilLiteral: ()) { self = .null } }
extension JSONValue: ExpressibleByBooleanLiteral { public init(booleanLiteral v: Bool) { self = .bool(v) } }
extension JSONValue: ExpressibleByIntegerLiteral { public init(integerLiteral v: Int64) { self = .integer(v) } }
extension JSONValue: ExpressibleByFloatLiteral { public init(floatLiteral v: Double) { self = .double(v) } }
extension JSONValue: ExpressibleByStringLiteral { public init(stringLiteral v: String) { self = .string(v) } }
extension JSONValue: ExpressibleByArrayLiteral { public init(arrayLiteral v: JSONValue...) { self = .array(v) } }
extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral pairs: (String, JSONValue)...) {
        self = .object(Dictionary(pairs, uniquingKeysWith: { _, last in last }))
    }
}

enum JSONFields {
    static let maximumBytes = 1_048_576

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func capture(_ fields: [String: JSONValue], limit: Int) throws -> Data {
        guard fields.count <= 1024 else { throw SDKError.invalidInput("More than 1,024 fields") }
        // Bound the traversal before encoding so hostile input cannot allocate an unbounded snapshot.
        var budget = limit
        try validate(.object(fields), depth: 0, budget: &budget)
        let data = try encode(fields)
        guard data.count <= limit else { throw SDKError.invalidInput("JSON exceeds \(limit) bytes") }
        return data
    }

    private static func validate(_ value: JSONValue, depth: Int, budget: inout Int) throws {
        budget -= 1
        guard budget >= 0, depth <= 32 else { throw SDKError.invalidInput("JSON size or depth exceeded") }
        switch value {
        case .double(let number):
            guard number.isFinite else { throw SDKError.invalidInput("Nonfinite JSON number") }
        case .string(let string): budget -= string.utf8.count
        case .array(let values):
            for v in values { try validate(v, depth: depth + 1, budget: &budget) }
        case .object(let fields):
            for (key, v) in fields {
                budget -= key.utf8.count
                try validate(v, depth: depth + 1, budget: &budget)
            }
        default: break
        }
        guard budget >= 0 else { throw SDKError.invalidInput("JSON size exceeded") }
    }

    static func decode(_ data: Data) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: data)
    }
}
