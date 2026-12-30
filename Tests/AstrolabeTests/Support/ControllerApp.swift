import Foundation
import Testing
@testable import Astrolabe

struct ServiceSample: Equatable, Sendable {
    let version: Int
}

@Resource
struct Service: RemovableResource {
    static let kind = "tests.service"
    @TaskLocal static var policy: RetryPolicy = .retry()
    static var retryPolicy: RetryPolicy { policy }
    static var timeout: Duration { .seconds(10) }
    let name: String
    let minimum: Int
    var id: ResourceID { ResourceID(name) }
    var checkInterval: Duration { .seconds(30) }
    @Status var status: ServiceSample?

    init(_ name: String = "service", _ minimum: Int = 1) {
        self.name = name
        self.minimum = minimum
    }

    func satisfied() async throws -> Satisfaction {
        try await ControllerApp.current!.check(self, $status)
    }

    func rollout() async throws -> Satisfaction {
        try await ControllerApp.current!.install(self, $status)
    }

    func remove() async throws {
        try await ControllerApp.current!.uninstall(self)
    }
}

@Resource(.readOnly)
struct ConfigurationInput {
    static let kind = "tests.configuration"
    let id = ResourceID("configuration")
    var checkInterval: Duration { .seconds(5) }

    func read() async throws -> Bool { try await ControllerApp.current!.readInput() }
}

extension EnvironmentValues {
    var testService: ResourceState<ServiceSample> { self[Service.self, id: Service().id] }
    var testInput: ResourceState<Bool> { self[ConfigurationInput()] }
}

@MainActor
final class ControllerApp: Astrolabe {
    struct Unavailable: Error {}
    @TaskLocal static var current: ControllerApp?
    @Environment(\.testService) var primary
    @Environment(\.testInput) var input
    var targets: [Service] = [Service()]
    var removals: [Service] = []
    var gated = false
    var selfGate = false
    var inverted = false
    var probe = false
    var configuration: Bool? = true
    var versions: [String: Int] = [:]
    var calls: [String] = []
    var held: Set<String> = []
    var failing: Set<String> = []
    var blocked: Set<String> = []
    var afterWrite: Satisfaction = .satisfied
    var publishSamples = true
    var evaluations = 0
    var active: Set<String> = []
    var overlapping = false
    var delayed: Task<Void, Never>?
    var lateRead: Int?

    var body: some Component {
        let _ = evaluated()
        if probe {
            ConfigurationInput()
            if input.isReady, input.status == true { Service("fromInput") }
        }
        for target in targets { target }
        for resource in removals { resource.absent() }
        if gated {
            if let version = primary.status?.version, version > 0 { Service("diagnostics") }
            if primary.isReady { Service("dependent") }
        }
        if selfGate && primary.isReady { Service() }
        if inverted && !primary.isReady { Service() }
    }

    private func evaluated() { evaluations += 1 }

    private func begin(_ kind: String, _ service: Service) -> String {
        if !active.insert(service.name).inserted { overlapping = true }
        let call = "\(kind):\(service.name):\(service.minimum)"
        calls.append(call)
        return call
    }

    private func wait(_ call: String) async throws {
        while held.contains(call) { await realSleep(.milliseconds(1)) }
        if failing.contains(call) { throw Unavailable() }
    }

    func readInput() async throws -> Bool {
        calls.append("probe")
        try await wait("probe")
        guard let configuration else { throw Unavailable() }
        return configuration
    }

    func check(_ service: Service, _ status: Status<ServiceSample>) async throws -> Satisfaction {
        let call = begin("check", service)
        defer { active.remove(service.name) }
        let version = versions[service.name] ?? 0
        try await wait(call)
        if publishSamples { await status.publish(ServiceSample(version: version)) }
        if held.contains("late:\(call)") {
            delayed = Task {
                try? await wait("late:\(call)")
                await status.publish(ServiceSample(version: 999))
                lateRead = status.wrappedValue?.version
            }
        }
        try await wait("published:\(call)")
        if blocked.contains(call) { return .blocked(reason: "Login required") }
        return version >= service.minimum ? .satisfied : .drifted(reason: "Too old")
    }

    func install(_ service: Service, _ status: Status<ServiceSample>) async throws -> Satisfaction {
        let call = begin("install", service)
        defer { active.remove(service.name) }
        try await wait(call)
        if afterWrite == .satisfied {
            versions[service.name] = service.minimum
            await status.publish(ServiceSample(version: service.minimum))
        }
        try await wait("published:\(call)")
        return afterWrite
    }

    func uninstall(_ service: Service) async throws {
        let call = begin("remove", service)
        defer { active.remove(service.name) }
        try await wait(call)
        versions[service.name] = nil
    }
}

@MainActor
final class ControllerHarness {
    let app = ControllerApp()
    let clock = ManualClock()
    let logs = RecordingTelemetry()
    let directory: TemporaryDirectory
    var engine: Engine<ControllerApp>!
    var task: Task<Void, Never>?
    var state: ResourceState<ServiceSample> { engine.environment.testService }
    var record: Record? { engine.store.records["service"] }

    init() throws { directory = try TemporaryDirectory() }

    func start(_ mode: EngineMode = .apply, policy: RetryPolicy = .retry()) {
        let current = Engine(app: app, resourceTypes: [Service.self], store: RecordStore(url: directory.recordsURL),
                             clock: clock, mode: mode, telemetry: logs)
        engine = current
        task = Task {
            await ControllerApp.$current.withValue(app) {
                await Service.$policy.withValue(policy) { await current.run() }
            }
        }
    }

    func stop() async {
        app.held.removeAll()
        task?.cancel()
        await task?.value
        task = nil
    }

    func settle(sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually("engine idle", sourceLocation: sourceLocation) {
            self.engine.wake.isParked && self.engine.controllers.values.allSatisfy { $0.operation == nil }
        }
    }

    func refresh(sourceLocation: SourceLocation = #_sourceLocation) async {
        engine.invalidate()
        await settle(sourceLocation: sourceLocation)
    }

    func tick(_ seconds: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        clock.advance(by: .seconds(seconds))
        engine.wake.signal()
        await settle(sourceLocation: sourceLocation)
    }
}
