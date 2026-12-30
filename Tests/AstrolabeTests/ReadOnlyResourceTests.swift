import Foundation
import Testing
@testable import Astrolabe

@Resource(.readOnly)
private struct Inventory {
    static let kind = "tests.inventory"
    let id: ResourceID
    let samples: [ServiceSample]

    func read() -> [ServiceSample] { samples }
}

@MainActor
private struct InventoryApp: Astrolabe {
    let empty = Inventory(id: ResourceID("empty"), samples: [])
    let installed = Inventory(id: ResourceID("installed"), samples: [ServiceSample(version: 2)])

    var body: some Component {
        empty
        installed
    }
}

@Resource(.readOnly)
private struct OwnerInput {
    static let kind = "tests.ownerInput"
    let id = ResourceID("ownerInput")
    let url: URL
    var checkInterval: Duration { .seconds(5) }

    func read() throws -> String { try String(contentsOf: url, encoding: .utf8) }
}

@MainActor
private final class OwnerApp: Astrolabe {
    @Environment(\.self) var environment
    var input: OwnerInput?

    var body: some Component {
        CommandLineTools()
        if let input {
            input
            let owner = environment[input]
            if environment.commandLineTools.isReady, owner.isReady, let name = owner.status {
                Homebrew(owner: name)
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct ReadOnlyResourceTests {
    @Test func changingTheRequestedOwnerRepairsHomebrewWithoutReinstallingIt() async throws {
        let directory = try TemporaryDirectory()
        let input = OwnerInput(url: directory.url.appendingPathComponent("owner"))
        try "ops".write(to: input.url, atomically: true, encoding: .utf8)
        let app = OwnerApp()
        app.input = input
        let clock = ManualClock()
        let brew = FakeHomebrewSystem(owner: "ops")
        let store = RecordStore(url: directory.recordsURL)
        try await withCLT(FakeCLTSystem(installed: CLTVersion("26.4")!)) { _ in
            try await withHomebrew(brew) { _ in
                let engine = Engine(app: app, resourceTypes: ResourceRecords.linkedTypes(), store: store, clock: clock)
                let task = Task { await engine.run() }
                defer { task.cancel() }
                await eventually { engine.environment.homebrew.isReady }
                #expect(brew.changes.isEmpty)
                try "alice".write(to: input.url, atomically: true, encoding: .utf8)
                clock.advance(by: .seconds(5))
                await eventually {
                    engine.environment.homebrew.isReady && engine.environment.homebrew.status?.owners == ["alice"]
                }
                #expect(brew.changes == [.reown("alice")])
                #expect(store.records[input.id.rawValue] == nil)
                task.cancel()
                await task.value
            }
        }
    }

    @Test func oneTypeCanReadMultipleIDsWithoutEncodingTheirConfigurationOrResults() async throws {
        let app = InventoryApp()
        let directory = try TemporaryDirectory()
        let linked = ResourceRecords.linkedTypes()
        #expect(!linked.contains { $0 == Inventory.self })
        #expect(!linked.contains { $0 == ConfigurationInput.self })
        let engine = Engine(app: app, resourceTypes: linked, store: RecordStore(url: directory.recordsURL))
        let task = Task { await engine.run() }
        await eventually { engine.environment[app.empty].isReady && engine.environment[app.installed].isReady }
        #expect(engine.environment[app.empty].status == [])
        #expect(engine.environment[Inventory.self, id: app.installed.id].status == app.installed.samples)
        #expect(engine.controllers[app.empty.id]?.verified == nil)
        #expect(engine.store.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.recordsURL.path))
        task.cancel()
        await task.value
    }

    @Test func falseIsReadyAndAnErrorClearsTheValueUntilTheRetrySucceeds() async throws {
        let h = try ControllerHarness()
        h.app.targets = []
        h.app.probe = true
        h.app.configuration = false
        h.start()
        await h.settle()
        #expect(h.engine.environment.testInput.isReady)
        #expect(h.engine.environment.testInput.status == false)
        #expect(h.engine.controllers[ResourceID("fromInput")] == nil)
        h.app.configuration = nil
        await h.tick(5)
        #expect(h.engine.environment.testInput.condition == .failed(message: "Unavailable"))
        #expect(h.engine.environment.testInput.status == nil)
        h.app.configuration = true
        await h.tick(14)
        #expect(!h.engine.environment.testInput.isReady)
        #expect(h.engine.store.records.isEmpty)
        await h.tick(1)
        #expect(h.engine.environment.testInput.status == true)
        #expect(h.app.versions["fromInput"] == 1)
        #expect(Set(h.engine.store.records.keys) == ["fromInput"])
        await h.stop()
    }

    @Test func timedOutReadsCannotPublishAndDoNotBecomeWriteIntents() async throws {
        let h = try ControllerHarness()
        h.app.targets = []
        h.app.probe = true
        h.app.held = ["probe"]
        h.start()
        await eventually { h.app.calls == ["probe"] }
        h.clock.advance(by: .seconds(60))
        h.engine.wake.signal()
        await eventually { h.engine.environment.testInput.condition == .failed(message: "Timed out") }
        h.app.held = []
        await h.settle()
        #expect(h.engine.environment.testInput.status == nil)
        #expect(h.engine.store.records.isEmpty)
        #expect(h.app.versions.isEmpty)
        await h.stop()
    }

    @Test func aReadOnlyTargetCannotStartAWriteEvenIfDriftIsReported() throws {
        let resource = AnyResource(ConfigurationInput())
        let controller = ResourceController(resource, now: .zero)
        let decision = controller.accept(.drifted(reason: "unexpected"), from: .check, now: .zero)
        #expect(decision == .drifted(reason: "unexpected"))
        #expect(controller.next == .check)
        #expect(controller.due == .seconds(5))
        #expect(throws: AnyResource.UnsupportedWrite.self) { try resource.encode() }
        #expect(resource.timeout == .seconds(60))
        #expect(AnyResource(HomebrewInstall(owner: "ops")).timeout == .seconds(3 * 3600))
    }
}
