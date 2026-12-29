public protocol Probe: Sendable {
    associatedtype Value: Equatable & Sendable
    static var checkInterval: Duration { get }
    static var timeout: Duration { get }
    static func read() async throws -> Value
}

extension Probe {
    public static var checkInterval: Duration { .seconds(60) }
    public static var timeout: Duration { .seconds(60) }
}

extension EnvironmentValues {
    public subscript<P: Probe>(_ type: P.Type) -> ResourceState<P.Value> {
        self[ProbeResource<P>.self, id: ProbeResource<P>().id]
    }
}

extension ComponentBuilder {
    public static func buildExpression<P: Probe>(_ probe: P.Type) -> some Component {
        buildExpression(ProbeResource<P>())
    }
}

protocol ReadOnlyResource {}

struct ProbeResource<P: Probe>: Resource, ReadOnlyResource {
    typealias Observation = P.Value
    static var kind: String { "probe:\(String(reflecting: P.self))" }
    static var timeout: Duration { P.timeout }
    var id: ResourceID { ResourceID(Self.kind) }
    var checkInterval: Duration { P.checkInterval }
    static var __resourceRecord: __ResourceRecord { preconditionFailure("Probes are never persisted") }

    func satisfied() async throws -> Satisfaction {
        await Status<P.Value>().publish(try await P.read())
        return .satisfied
    }

    func rollout() async throws -> Satisfaction { preconditionFailure("Probes cannot drift") }
}
