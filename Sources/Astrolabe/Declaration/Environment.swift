import Synchronization

struct StatusRegistry: Sendable {
    struct Entry: Equatable, Sendable {
        let type: ObjectIdentifier
        let presence: Presence
        var condition: ResourceCondition
        var observation: ObservationValue?
    }

    private(set) var entries: [ResourceID: Entry] = [:]

    mutating func update(_ resource: AnyResource, _ condition: ResourceCondition, _ value: ObservationValue?) -> Bool {
        let next = Entry(type: ObjectIdentifier(resource.type), presence: resource.presence, condition: condition, observation: value)
        guard next != entries[resource.id] else { return false }
        entries[resource.id] = next
        return true
    }
}

final class MissingReads: Sendable {
    let keys = Mutex<[ResourceID: String]>([:])
}

public struct EnvironmentValues: Sendable {
    @TaskLocal static var current: EnvironmentValues?
    let registry: StatusRegistry
    var missingReads: MissingReads?

    public subscript<R: Resource>(_ resource: R) -> ResourceState<R.Observation> {
        self[R.self, id: resource.id]
    }

    public subscript<R: Resource>(_ type: R.Type, id id: ResourceID) -> ResourceState<R.Observation> {
        guard let entry = registry.entries[id], entry.type == ObjectIdentifier(type) else {
            missingReads?.keys.withLock { $0[id] = type.kind }
            return ResourceState(status: nil, condition: .unknown)
        }
        return ResourceState(status: entry.observation?.value as? R.Observation, condition: entry.condition)
    }
}

@MainActor
@propertyWrapper
public struct Environment<Value> {
    let keyPath: KeyPath<EnvironmentValues, Value>

    public init(_ keyPath: KeyPath<EnvironmentValues, Value>) { self.keyPath = keyPath }

    public var wrappedValue: Value {
        guard let values = EnvironmentValues.current else {
            preconditionFailure("@Environment is only available inside a component body")
        }
        return values[keyPath: keyPath]
    }
}
