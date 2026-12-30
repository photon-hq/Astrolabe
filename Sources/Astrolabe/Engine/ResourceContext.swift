import Synchronization

enum ResourceContext {
    @TaskLocal static var publisher: StatusPublisher?
    @TaskLocal static var isDryRun = false
    @TaskLocal static var cache: ObservationCache?
    @TaskLocal static var clock: EngineClock?

    static var now: Duration { clock?.now() ?? .zero }

    @concurrent
    static func execute(
        _ resource: AnyResource, kind: OperationKind, publisher: StatusPublisher,
        dryRun: Bool, cache: ObservationCache, clock: EngineClock
    ) async throws -> Satisfaction {
        try Task.checkCancellation()
        return try await $clock.withValue(clock) {
            try await $cache.withValue(cache) {
                try await $isDryRun.withValue(dryRun) {
                    try await $publisher.withValue(publisher) {
                        defer { publisher.close() }
                        switch kind {
                        case .check, .checkRollback:
                            return try await resource.base.satisfied()
                        case .rollout, .rollback:
                            guard let writable = resource.base as? any WritableResource else {
                                throw AnyResource.UnsupportedWrite()
                            }
                            return try await writable.rollout()
                        case .remove:
                            guard let removable = resource.base as? any RemovableResource else {
                                throw AnyResource.UnsupportedWrite()
                            }
                            try await removable.remove()
                            return .satisfied
                        }
                    }
                }
            }
        }
    }
}

final class StatusPublisher: Sendable {
    private struct State {
        var open = true
        var value: ObservationValue?
    }

    private let state = Mutex(State())
    private let receive: @MainActor @Sendable (ObservationValue) -> Bool

    init(receive: @escaping @MainActor @Sendable (ObservationValue) -> Bool) {
        self.receive = receive
    }

    func latest() -> (any Sendable)? { state.withLock { $0.value?.value } }

    func close() {
        state.withLock {
            $0.open = false
            $0.value = nil
        }
    }

    @MainActor
    func publish(_ next: ObservationValue) {
        state.withLock {
            guard $0.open, !Task.isCancelled, receive(next) else { return }
            $0.value = next
        }
    }
}

actor ObservationCache {
    private struct Entry {
        let number: Int
        let task: Task<any Sendable, Error>
        var expires: Duration?
    }

    private var sequence = 0
    private var entries: [String: Entry] = [:]

    func read<Value: Sendable>(
        _ key: String, for ttl: Duration, load: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if let entry = entries[key], entry.expires.map({ ResourceContext.now < $0 }) ?? true {
            return try await result(entry, key: key, ttl: ttl)
        }
        sequence += 1
        let entry = Entry(number: sequence, task: Task { try await load() })
        entries[key] = entry
        return try await result(entry, key: key, ttl: ttl)
    }

    private func result<Value: Sendable>(_ entry: Entry, key: String, ttl: Duration) async throws -> Value {
        let value: any Sendable
        do {
            value = try await entry.task.value
        } catch {
            if entries[key]?.number == entry.number { entries[key] = nil }
            throw error
        }
        guard entries[key]?.number == entry.number, let typed = value as? Value else { throw Invalidated() }
        if entries[key]?.expires == nil { entries[key]?.expires = ResourceContext.now + ttl }
        try Task.checkCancellation()
        return typed
    }

    func invalidate(_ key: String) {
        entries.removeValue(forKey: key)?.task.cancel()
    }

    struct Invalidated: Error {}
}
