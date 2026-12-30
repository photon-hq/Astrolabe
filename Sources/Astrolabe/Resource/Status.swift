public enum ResourceCondition: Equatable, Sendable {
    case unknown
    case ready
    case drifted(reason: String)
    case blocked(reason: String)
    case failed(message: String)
    case paused
    case absent
}

public struct ResourceState<Value: Equatable & Sendable>: Equatable, Sendable {
    public let status: Value?
    public let condition: ResourceCondition
    public var isReady: Bool { condition == .ready }
}

protocol ResourceFailure: Error {
    var failureMessage: String { get }
}

extension ResourceFailure where Self: CustomStringConvertible {
    var failureMessage: String { description }
}

struct ObservationValue: Sendable, Equatable {
    let value: any Sendable
    private let matches: @Sendable (any Sendable) -> Bool

    init<Value: Equatable & Sendable>(_ value: Value) {
        self.value = value
        matches = { ($0 as? Value) == value }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs.value) }
}

@propertyWrapper
public struct Status<Value: Sendable & Equatable>: Equatable, Sendable, Codable {
    public init() {}

    public var wrappedValue: Value? { ResourceContext.publisher?.latest() as? Value }
    public var projectedValue: Self { self }

    public func publish(_ value: Value) async {
        guard !Task.isCancelled, let channel = ResourceContext.publisher else { return }
        await channel.publish(ObservationValue(value))
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Value>(_ status: Status<Value>, forKey key: Key) throws {}
}

extension KeyedDecodingContainer {
    public func decode<Value>(_: Status<Value>.Type, forKey key: Key) throws -> Status<Value> {
        Status()
    }
}
