public struct ResourceID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ value: String) { self.init(rawValue: value) }
    public var description: String { rawValue }
}

public enum Satisfaction: Equatable, Sendable {
    case satisfied
    case drifted(reason: String)
    case blocked(reason: String)
}

public protocol Resource: Equatable, Sendable {
    associatedtype Observation: Equatable & Sendable = Never

    static var kind: String { get }
    var id: ResourceID { get }
    var checkInterval: Duration { get }
    static var retryPolicy: RetryPolicy { get }
    static var timeout: Duration { get }

    func satisfied() async throws -> Satisfaction
}

public protocol WritableResource: Resource, Codable {
    static var __resourceRecord: __ResourceRecord { get }

    func rollout() async throws -> Satisfaction
}

public protocol RemovableResource: WritableResource {
    func remove() async throws
}

extension RemovableResource {
    @MainActor public func absent() -> AbsentResource {
        AbsentResource(resource: self)
    }
}

public enum ResourceOption: Sendable {
    case readOnly
}

@attached(member, names: named(__resourceRecord), named(Observation))
@attached(extension, conformances: Resource, WritableResource)
public macro Resource() = #externalMacro(module: "AstrolabeMacros", type: "ResourceMacro")

@attached(member, names: named(Observation), named(satisfied))
@attached(extension, conformances: Resource)
public macro Resource(_ option: ResourceOption) = #externalMacro(module: "AstrolabeMacros", type: "ResourceMacro")

extension Resource {
    public var checkInterval: Duration { .seconds(60) }
    public static var retryPolicy: RetryPolicy { .retry() }
    public static var timeout: Duration { .seconds(60) }
}

extension WritableResource {
    public static var timeout: Duration { .seconds(60 * 60) }

    @available(*, unavailable, message: "conform with `@Resource`, so the engine can find the type at launch")
    public static var __resourceRecord: __ResourceRecord { fatalError() }
}
