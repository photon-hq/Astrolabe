import Foundation
import Testing
@testable import Astrolabe

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct ResourceControllerTests {
    @Test func semanticChangesOnlyRequestChecksAndRepeatedDriftRepairsOncePerCheck() async throws {
        let h = try ControllerHarness()
        h.app.versions["service"] = 3
        h.app.targets = [Service(), Service()]
        h.start()
        await h.settle()
        #expect(h.state.isReady)
        #expect(h.record?.managed == false)
        h.app.targets = [Service("service", 2)]
        await h.refresh()
        #expect(h.app.calls == ["check:service:1", "check:service:2"])
        #expect(h.state.status?.version == 3)
        let evaluations = h.app.evaluations
        await h.tick(30)
        #expect(h.app.evaluations == evaluations)
        for count in 1...2 {
            h.app.versions["service"] = nil
            await h.tick(30)
            #expect(h.state.isReady)
            #expect(h.record?.managed == true)
            #expect(h.record?.pending == nil)
            #expect(h.app.calls.suffix(2) == ["check:service:2", "install:service:2"])
            await h.tick(30)
            #expect(h.app.calls.filter { $0.hasPrefix("install:") }.count == count)
        }
        await h.stop()
    }

    @Test func anIntermediateObservationCanStartDiagnosticsButNeverConfersReadiness() async throws {
        let h = try ControllerHarness()
        h.app.gated = true
        h.app.held = ["published:install:service:1"]
        h.start()
        await eventually { h.app.calls.contains("install:diagnostics:1") }
        #expect(h.state.status?.version == 1)
        #expect(!h.state.isReady)
        #expect(!h.app.calls.contains("check:dependent:1"))
        #expect(h.record?.pending?.presence == .present)
        h.app.held.removeAll()
        await h.settle()
        #expect(h.app.calls.contains("install:dependent:1"))
        #expect(h.state.isReady)
        #expect(h.app.calls.filter { $0 == "check:service:1" }.count == 1)
        await h.stop()
    }

    @Test func anUnchangedCheckDoesNotFlapAndANewSampleRevokesReadiness() async throws {
        let h = try ControllerHarness()
        h.app.gated = true
        h.app.versions["service"] = 1
        h.start()
        await h.settle()
        h.app.held = ["published:check:service:1"]
        h.clock.advance(by: .seconds(30))
        await eventually { h.app.active.contains("service") }
        #expect(h.state.isReady)
        h.app.held.removeAll()
        await h.settle()
        h.app.versions["service"] = 2
        h.app.held = ["published:check:service:1"]
        h.clock.advance(by: .seconds(30))
        await eventually { h.state.status?.version == 2 && h.engine.controllers[ResourceID("dependent")]?.active == false }
        #expect(h.state.condition == .unknown)
        #expect(!h.app.calls.contains { $0.hasPrefix("remove:") })
        h.app.held.removeAll()
        await h.settle()
        #expect(h.state.isReady)
        h.app.publishSamples = false
        await h.tick(30)
        #expect(h.state.isReady)
        #expect(h.state.status == nil)
        await h.stop()
    }

    @Test func aReadFailureNeverWritesOrKeepsLastGoodDataAndCannotBypassBackoff() async throws {
        let h = try ControllerHarness()
        h.app.versions["service"] = 1
        h.start(policy: .rollback())
        await h.settle()
        h.app.failing = ["check:service:1"]
        await h.tick(30)
        #expect(h.state.condition == .failed(message: "Unavailable"))
        #expect(h.state.status == nil)
        h.app.targets = []
        await h.refresh()
        h.app.targets = [Service()]
        await h.refresh()
        await h.tick(14)
        #expect(h.app.calls == ["check:service:1", "check:service:1"])
        h.app.failing = []
        await h.tick(1)
        #expect(h.state.isReady)
        #expect(h.app.calls == Array(repeating: "check:service:1", count: 3))
        await h.stop()
    }

    @Test func blockedChecksWaitForTimeOrOneCoalescedReadinessSignal() async throws {
        let h = try ControllerHarness()
        h.app.blocked = ["check:service:1"]
        h.start()
        await h.settle()
        #expect(h.state.condition == .blocked(reason: "Login required"))
        #expect(h.state.status?.version == 0)
        for _ in 0..<100 { h.engine.invalidate() }
        await h.settle()
        #expect(h.app.calls == ["check:service:1"])
        h.app.targets.append(Service("other"))
        await h.refresh()
        #expect(h.app.calls.filter { $0 == "check:service:1" }.count == 2)
        await h.tick(300)
        #expect(h.logs.logs(named: "astrolabe.resource.still_blocked").count == 1)
        #expect(!h.app.calls.contains("install:service:1"))
        h.app.blocked = []
        await h.tick(30)
        #expect(h.state.isReady)
        await h.stop()
    }

    @Test func aBlockedOrStillDriftedRolloutDoesNotSpin() async throws {
        let h = try ControllerHarness()
        h.app.afterWrite = .drifted(reason: "Still too old")
        h.start()
        await h.settle()
        #expect(h.state.condition == .drifted(reason: "Still too old"))
        #expect(h.state.status == nil)
        #expect(h.record?.verified == nil)
        #expect(h.record?.pending != nil)
        await h.tick(14)
        #expect(h.app.calls == ["check:service:1", "install:service:1"])
        h.app.afterWrite = .blocked(reason: "Waiting")
        await h.tick(1)
        #expect(h.app.calls.count == 4)
        #expect(h.state.condition == .blocked(reason: "Waiting"))
        await h.tick(29)
        #expect(h.app.calls.count == 4)
        h.app.afterWrite = .satisfied
        await h.tick(1)
        #expect(h.state.isReady)
        await h.stop()
    }

    @Test func omissionPausesButOnlyExplicitAbsenceRemovesAndRechecks() async throws {
        let h = try ControllerHarness()
        h.start()
        await h.settle()
        let before = h.record
        h.app.targets = []
        await h.refresh()
        #expect(h.state.condition == .paused)
        #expect(h.state.status == nil)
        await h.tick(360)
        #expect(h.record == before)
        #expect(h.app.versions["service"] == 1)
        h.app.targets = [Service()]
        await h.refresh()
        #expect(h.app.calls == ["check:service:1", "install:service:1", "check:service:1"])
        h.app.targets = []
        h.app.removals = [Service()]
        await h.refresh()
        #expect(h.state.condition == .absent)
        #expect(!h.state.isReady)
        #expect(h.record == nil)
        #expect(h.app.versions["service"] == nil)
        h.app.versions["service"] = 5
        await h.tick(30)
        #expect(h.app.calls.suffix(2) == ["remove:service:1", "remove:service:1"])
        #expect(h.app.versions["service"] == nil)
        await h.stop()
    }

    @Test func conflictingIntentFreezesJustOneIDAndAlwaysReportsTheConflict() async throws {
        let h = try ControllerHarness()
        h.start()
        await h.settle()
        h.app.removals = [Service()]
        h.app.targets.append(Service("other"))
        await h.refresh()
        #expect(h.state.condition == .paused)
        #expect(h.app.versions["other"] == 1)
        #expect(h.logs.logs(named: "astrolabe.declaration.conflict").count == 1)
        h.app.removals = []
        h.app.targets.append(Service("service", 2))
        await h.refresh()
        #expect(h.state.condition == .paused)
        #expect(h.app.versions["service"] == 1)
        h.app.targets = [Service()]
        await h.refresh()
        #expect(h.state.isReady)
        #expect(h.app.calls.last == "check:service:1")
        await h.stop()
    }

    @Test func aSlowCheckCannotPublishAcrossABAOrOverlapItsSuccessor() async throws {
        let h = try ControllerHarness()
        h.app.held = ["check:service:1"]
        h.app.versions["service"] = 9
        h.start()
        await eventually { h.app.active.contains("service") }
        h.app.targets = [Service("service", 2), Service("other")]
        h.engine.invalidate()
        await eventually { h.app.versions["other"] == 1 }
        h.app.versions["service"] = 4
        h.app.targets = [Service(), Service("other")]
        h.engine.invalidate()
        await eventually { h.engine.controllers[Service().id]?.target == AnyResource(Service()) }
        #expect(h.state.condition == .unknown)
        #expect(h.record == nil)
        #expect(h.app.calls.filter { $0.contains(":service:") }.count == 1)
        h.app.held = []
        await h.settle()
        #expect(h.state.status?.version == 4)
        #expect(!h.app.overlapping)
        #expect(h.app.calls.filter { $0.contains(":service:") } == ["check:service:1", "check:service:1"])
        await h.stop()
    }

    @Test func aLateChildCannotPublishEvenWhileAnotherCallIsActive() async throws {
        let h = try ControllerHarness()
        h.app.versions["service"] = 1
        h.app.held = ["late:check:service:1"]
        h.start()
        await h.settle()
        #expect(h.app.delayed != nil)
        h.app.held.insert("check:service:1")
        h.clock.advance(by: .seconds(30))
        await eventually { h.app.active.contains("service") }
        h.app.held.remove("late:check:service:1")
        await h.app.delayed?.value
        #expect(h.app.lateRead == nil)
        #expect(h.state.status?.version == 1)
        h.app.held = []
        await h.settle()
        await h.stop()
    }

    @Test func timeoutsRevokeResultsImmediatelyButNeverStartOverlappingWork() async throws {
        let h = try ControllerHarness()
        h.app.held = ["check:service:1"]
        h.start()
        await eventually { h.app.active.contains("service") }
        h.clock.advance(by: .seconds(10))
        await eventually { h.state.condition == .failed(message: "Timed out") }
        #expect(h.state.status == nil)
        h.clock.advance(by: .seconds(60))
        await eventually { !h.logs.logs(named: "astrolabe.operation.wedged").isEmpty }
        #expect(h.app.calls == ["check:service:1"])
        h.app.versions["service"] = 1
        h.app.held = []
        await h.settle()
        #expect(h.app.calls == ["check:service:1", "check:service:1"])
        #expect(h.state.isReady)
        #expect(!h.app.overlapping)
        await h.stop()
    }

    @Test func probeErrorsOnlyPauseTheirConsumersAndNeverCreateRecoveryRecords() async throws {
        let h = try ControllerHarness()
        h.app.probe = true
        h.app.held = ["probe"]
        h.start()
        await eventually { h.state.isReady }
        #expect(h.app.versions["fromInput"] == nil)
        h.app.held = []
        await h.settle()
        #expect(h.app.versions["fromInput"] == 1)
        h.app.configuration = nil
        await h.tick(5)
        #expect(h.engine.environment.testInput.status == nil)
        #expect(h.engine.controllers[ResourceID("fromInput")]?.active == false)
        #expect(h.state.isReady)
        #expect(Set(h.engine.store.records.keys) == ["fromInput", "service"])
        h.app.configuration = true
        await h.tick(15)
        #expect(h.engine.controllers[ResourceID("fromInput")]?.active == true)
        #expect(h.app.calls.filter { $0.contains(":fromInput:") }.count == 3)
        await h.stop()
    }

    @Test func circularGatesAreDiagnosedWithoutAnUnboundedBusyLoop() async throws {
        let h = try ControllerHarness()
        h.app.selfGate = true
        h.app.targets = []
        h.start()
        await h.settle()
        #expect(h.state.condition == .unknown)
        #expect(h.app.calls.isEmpty)
        #expect(h.logs.logs(named: "astrolabe.declaration.undeclared_read").count == 1)
        h.app.selfGate = false
        h.app.inverted = true
        h.app.targets = [Service("other")]
        await h.refresh()
        #expect(h.app.evaluations < 50)
        #expect(h.logs.logs(named: "astrolabe.declaration.unstable").count == 1)
        #expect(h.app.versions["other"] == 1)
        #expect(h.state.condition == .paused)
        await h.stop()
    }

    @Test func dryRunOnlyChecksAndReportsExplicitRemovalAsUnverified() async throws {
        let h = try ControllerHarness()
        h.app.removals = [Service("old")]
        h.app.versions["old"] = 1
        h.start(.dryRun)
        await h.settle()
        #expect(h.state.condition == .drifted(reason: "Too old"))
        #expect(h.app.calls == ["check:service:1"])
        #expect(h.app.versions == ["old": 1])
        let old = try #require(h.engine.controllers[ResourceID("old")]?.target)
        #expect(h.engine.describe(old, .unknown).contains("ensure absent (not verified)"))
        #expect(h.engine.describe(AnyResource(Service()), h.state.condition).contains("would roll out"))
        await h.tick(30)
        #expect(h.app.calls == ["check:service:1", "check:service:1"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.directory.url.path).isEmpty)
        await h.stop()
    }
}
