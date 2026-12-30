import Foundation
import Testing
@testable import Astrolabe

private struct ConflictingService: Resource {
    static let kind = Service.kind
    static var __resourceRecord: __ResourceRecord { preconditionFailure() }
    var id: ResourceID { Service().id }
    func satisfied() async throws -> Satisfaction { .satisfied }
    func rollout() async throws -> Satisfaction { .satisfied }
}

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct ControllerRecoveryTests {
    @Test func anAmbiguousKindCannotDecodeRecordsOrStopOtherControllers() async throws {
        let directory = try TemporaryDirectory()
        let app = ControllerApp()
        app.probe = true
        app.configuration = false
        let types: [any Resource.Type] = [Service.self, ConflictingService.self]
        #expect(throws: ResourceRegistry.Conflict.self) { try ResourceRegistry(types) }
        let engine = Engine(app: app, resourceTypes: types, store: RecordStore(url: directory.recordsURL))
        let run = Task { await ControllerApp.$current.withValue(app) { await engine.run() } }
        await eventually { engine.environment.testInput.isReady }
        #expect(engine.environment.testService.condition == .paused)
        #expect(engine.environment[ConflictingService.self, id: Service().id].condition == .unknown)
        #expect(app.calls == ["probe"])
        #expect(engine.store.records.isEmpty)
        run.cancel()
        await run.value
    }

    @Test func retryAlwaysRechecksAndDoesNotReinstallAfterExternalRecovery() async throws {
        let h = try ControllerHarness()
        h.app.failing = ["install:service:1"]
        h.start(policy: .retry(Backoff(initial: .seconds(20))))
        await h.settle()
        #expect(h.state.condition == .failed(message: "Unavailable"))
        #expect(h.record?.pending?.presence == .present)
        #expect(h.record?.verified == nil)
        h.app.targets = []
        await h.refresh()
        h.app.targets = [Service()]
        await h.refresh()
        await h.tick(19)
        #expect(h.app.calls.filter { $0 == "install:service:1" }.count == 1)
        h.app.versions["service"] = 1
        await h.tick(1)
        #expect(h.app.calls.last == "check:service:1")
        #expect(h.state.isReady)
        #expect(h.record?.pending == nil)
        #expect(h.record?.managed == false)
        await h.stop()
    }

    @Test func waitFreezesWritesThroughPauseUntilAReadVerifiesRecovery() async throws {
        let h = try ControllerHarness()
        h.app.failing = ["install:service:1"]
        h.start(policy: .wait)
        await h.settle()
        h.app.failing = []
        await h.tick(30)
        h.app.targets = []
        await h.refresh()
        h.app.targets = [Service()]
        await h.refresh()
        await h.tick(300)
        #expect(h.app.calls.filter { $0.hasPrefix("install") }.count == 1)
        h.app.versions["service"] = 1
        await h.tick(30)
        #expect(h.state.isReady)
        h.app.versions["service"] = nil
        await h.tick(30)
        #expect(h.app.calls.filter { $0.hasPrefix("install") }.count == 2)
        #expect(h.state.isReady)
        await h.stop()
    }

    @Test func waitingRemovalNeverRunsAnInstallAndIsReleasedByADifferentIntent() async throws {
        let h = try ControllerHarness()
        h.app.targets = []
        h.app.removals = [Service()]
        h.app.versions["service"] = 1
        h.app.failing = ["remove:service:1"]
        h.start(policy: .wait)
        await h.settle()
        await h.tick(3600)
        #expect(h.app.calls == ["remove:service:1"])
        #expect(h.record?.pending?.presence == .absent)
        h.app.targets = [Service()]
        h.app.removals = []
        await h.refresh()
        #expect(h.app.calls == ["remove:service:1", "check:service:1"])
        #expect(h.state.isReady)
        await h.stop()
    }

    @Test func rollbackRechecksBothTargetsAndNeverPublishesTheOldReadiness() async throws {
        let h = try ControllerHarness()
        h.start(policy: .rollback())
        await h.settle()
        let old = h.record?.verified
        h.app.calls = []
        h.app.versions["service"] = nil
        h.app.failing = ["install:service:2"]
        h.app.targets = [Service("service", 2)]
        await h.refresh()
        #expect(h.app.calls == ["check:service:2", "install:service:2", "check:service:2", "check:service:1", "install:service:1"])
        #expect(h.app.versions["service"] == 1)
        #expect(!h.state.isReady)
        #expect(h.state.status?.version == 0)
        #expect(h.record?.verified == old)
        #expect(h.record?.pending == nil)
        h.app.failing = []
        await h.tick(15)
        #expect(h.app.calls.suffix(2) == ["check:service:2", "install:service:2"])
        #expect(h.state.isReady)
        #expect(h.record?.verified != old)
        await h.stop()
    }

    @Test func rollbackDoesNotWriteWhenTheOldTargetIsAlreadySatisfied() async throws {
        let h = try ControllerHarness()
        h.app.versions["service"] = 1
        h.start(policy: .rollback())
        await h.settle()
        h.app.targets = [Service("service", 2)]
        h.app.failing = ["install:service:2"]
        await h.refresh()
        #expect(h.app.calls.suffix(3) == ["install:service:2", "check:service:2", "check:service:1"])
        #expect(!h.state.isReady)
        #expect(h.record?.managed == false)
        await h.stop()
    }

    @Test func rollbackWithoutASnapshotAndFailedRemovalBothOnlyRetryTheOriginalIntent() async throws {
        let h = try ControllerHarness()
        h.app.failing = ["install:service:1"]
        h.start(policy: .rollback())
        await h.settle()
        #expect(h.app.calls == ["check:service:1", "install:service:1"])
        h.app.failing = []
        await h.tick(15)
        #expect(h.state.isReady)
        h.app.targets = []
        h.app.removals = [Service()]
        h.app.failing = ["remove:service:1"]
        await h.refresh()
        #expect(h.record?.verified != nil)
        h.app.failing = []
        await h.tick(15)
        #expect(h.app.calls.suffix(2) == ["remove:service:1", "remove:service:1"])
        #expect(h.state.condition == .absent)
        #expect(h.record == nil)
        await h.stop()
    }

    @Test func interruptedRemovalIsJournaledAndNeverReplayedAfterADeclarationChange() async throws {
        let h = try ControllerHarness()
        h.start()
        await h.settle()
        let verified = h.record?.verified
        h.app.held = ["remove:service:1"]
        h.app.targets = []
        h.app.removals = [Service()]
        h.engine.invalidate()
        await eventually { h.app.active.contains("service") }
        let disk = RecordStore(url: h.directory.recordsURL)
        try disk.load()
        #expect(disk.records["service"]?.verified == verified)
        #expect(disk.records["service"]?.pending?.presence == .absent)
        h.app.removals = []
        h.engine.invalidate()
        await eventually { h.state.condition == .paused }
        h.app.held = []
        await h.settle()
        #expect(h.record?.pending?.presence == .absent)
        await h.stop()
        h.app.calls = []
        h.start()
        await h.settle()
        #expect(h.state.condition == .unknown)
        #expect(h.app.calls.isEmpty)
        #expect(h.record?.pending?.presence == .absent)
        h.app.versions["service"] = 1
        h.app.targets = [Service()]
        h.app.held = ["check:service:1"]
        h.engine.invalidate()
        await eventually { h.app.active.contains("service") }
        #expect(!h.state.isReady)
        #expect(h.state.status == nil)
        h.app.held = []
        await h.settle()
        #expect(h.app.calls == ["check:service:1"])
        #expect(h.record?.pending == nil)
        #expect(h.state.isReady)
        await h.stop()
    }

    @Test func aTimedOutWriteDoesNotCommitEvenIfItActuallyFinished() async throws {
        let h = try ControllerHarness()
        h.app.held = ["published:install:service:1"]
        h.start()
        await eventually { h.state.status?.version == 1 }
        h.clock.advance(by: .seconds(10))
        await eventually { h.state.condition == .failed(message: "Timed out") }
        h.app.held = []
        await h.settle()
        #expect(h.record?.verified == nil)
        #expect(h.record?.pending != nil)
        #expect(h.state.status == nil)
        await h.tick(15)
        #expect(h.state.isReady)
        #expect(h.app.calls == ["check:service:1", "install:service:1", "check:service:1"])
        await h.stop()
    }

    @Test func shutdownIsBoundedAndLateResultsCannotTouchTheJournal() async throws {
        let h = try ControllerHarness()
        h.app.held = ["install:service:1"]
        h.start()
        await eventually { h.app.calls.last == "install:service:1" && h.app.active.contains("service") }
        h.task?.cancel()
        await eventually { h.engine.controllers[Service().id]?.operation?.cancellation == .shutdown }
        h.clock.advance(by: Scheduler.shutdownGrace)
        await h.task?.value
        #expect(h.logs.logs(named: "astrolabe.engine.shutdown_abandoned").count == 1)
        h.app.held = []
        await eventually { h.engine.controllers[Service().id]?.operation == nil }
        #expect(h.record?.verified == nil)
        #expect(h.record?.pending != nil)
        #expect(!h.state.isReady)
        await h.stop()
    }

    @Test func aLegacySnapshotIsRecheckedBackedUpAndMigratedWithoutClaimingOwnership() async throws {
        let h = try ControllerHarness()
        let original = Data(#"{"version":1,"records":{"service":{"kind":"tests.service","hash":"obsolete","snapshot":{"name":"service","minimum":1}},"foreign":{"kind":"future","hash":"v1","snapshot":{"foo":12}},"bad":{"data":[1,2]}}}"#.utf8)
        try original.write(to: h.directory.recordsURL)
        h.app.versions["service"] = 2
        h.start()
        await h.settle()
        #expect(h.app.calls == ["check:service:1"])
        #expect(h.record?.managed == false)
        #expect(h.state.isReady)
        let files = try FileManager.default.contentsOfDirectory(at: h.directory.url, includingPropertiesForKeys: nil)
        let backup = try #require(files.first { $0.pathExtension == "bak" })
        #expect(try Data(contentsOf: backup) == original)
        let data = try Data(contentsOf: h.directory.recordsURL)
        guard case .object(let migrated) = try JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let records) = migrated["records"] else { Issue.record("Missing records"); return }
        #expect(migrated["version"] == .int(2))
        #expect(records["bad"] == .object(["data": .array([.int(1), .int(2)])]))
        #expect(records["foreign"] == .object(["kind": .string("future"), "hash": .string("v1"), "snapshot": .object(["foo": .int(12)])]))
        #expect(records["service"] == .object(["kind": .string(Service.kind), "managed": .bool(false),
                                               "verified": .object(["name": .string("service"), "minimum": .int(1)])]))
        await h.stop()
    }

    @Test func corruptOrFutureStoresNeverAuthorizeWrites() async throws {
        for text in ["not-json", #"{"version":3,"records":{}}"#] {
            let h = try ControllerHarness()
            let original = Data(text.utf8)
            try original.write(to: h.directory.recordsURL)
            h.start()
            await h.settle()
            #expect(!h.state.isReady)
            #expect(h.app.calls == ["check:service:1"])
            #expect(try Data(contentsOf: h.directory.recordsURL) == original)
            #expect(!h.logs.logs(named: "astrolabe.records.write_failed").isEmpty)
            await h.stop()
        }
    }

    @Test func anIncompatibleSnapshotBlocksOnlyItsOwnID() async throws {
        let h = try ControllerHarness()
        let data = Data(#"{"version":2,"records":{"service":{"kind":"tests.service","verified":{"name":"wrong","minimum":1},"managed":true}}}"#.utf8)
        try data.write(to: h.directory.recordsURL)
        h.app.targets.append(Service("other"))
        h.start()
        await h.settle()
        #expect(h.state.condition == .failed(message: "Incompatible recovery record"))
        #expect(h.app.calls == ["check:other:1", "install:other:1"])
        #expect(h.record?.verified == .object(["name": .string("wrong"), "minimum": .int(1)]))
        await h.stop()
    }

    @Test func statusDoesNotNeedCodableAndTheLinkedTypeDecodesTheOriginalIdentity() throws {
        let linked = ResourceRecords.linkedTypes()
        #expect(linked.filter { $0 == Service.self }.count == 1)
        let registry = try ResourceRegistry(linked)
        let resource = AnyResource(Service())
        let snapshot = try resource.encode()
        #expect(snapshot == .object(["name": .string("service"), "minimum": .int(1)]))
        #expect(try AnyResource.decode(kind: resource.kind, snapshot, registry: registry) == resource)
        #expect(!resource.accepts(ObservationValue(3)))
        #expect(resource.accepts(ObservationValue(ServiceSample(version: 3))))
    }
}
