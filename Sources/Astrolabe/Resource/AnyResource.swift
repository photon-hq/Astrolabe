import Foundation

enum Presence: String, Codable, Sendable {
    case present
    case absent
}

struct AnyResource: Sendable, Equatable {
    let base: any Resource
    let presence: Presence

    init(_ base: any Resource, presence: Presence = .present) {
        self.base = base
        self.presence = presence
    }

    var id: ResourceID { base.id }
    var type: any Resource.Type { Swift.type(of: base) }
    var isWritable: Bool { base is any WritableResource }
    var kind: String { type.kind }
    var policy: RetryPolicy { type.retryPolicy }
    var timeout: Duration { type.timeout }
    var interval: Duration { base.checkInterval }

    func accepts(_ observation: ObservationValue) -> Bool {
        func matches<R: Resource>(_ target: R) -> Bool { observation.value is R.Observation }
        return matches(base)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        func equal<R: Resource>(_ resource: R) -> Bool {
            guard let other = rhs.base as? R else { return false }
            return resource == other
        }
        return lhs.presence == rhs.presence && lhs.type == rhs.type && equal(lhs.base)
    }

    func encode() throws -> JSONValue {
        guard let writable = base as? any WritableResource else { throw UnsupportedWrite() }
        let data = try JSONEncoder().encode(writable)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func decode(kind: String, _ json: JSONValue, registry: ResourceRegistry) throws -> AnyResource {
        guard let type = registry.type(for: kind) as? any WritableResource.Type else {
            throw DecodeError.unknownKind(kind)
        }
        let data = try JSONEncoder().encode(json)
        return try AnyResource(JSONDecoder().decode(type, from: data))
    }

    enum DecodeError: Error, Equatable {
        case unknownKind(String)
    }

    struct UnsupportedWrite: Error {}
}
