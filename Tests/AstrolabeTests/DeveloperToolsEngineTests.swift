import Foundation
import Testing
@testable import Astrolabe

@MainActor
private final class DeveloperMac: Astrolabe {
    @Environment(\.commandLineTools) var tools
    @Environment(\.homebrew) var homebrew
    var manage = true
    var removeTools = false
    var minimum = "1.0"
    var removed: [String] = []

    var body: some Component {
        if manage {
            CommandLineTools(version: .latest)
            if tools.isReady {
                Homebrew(owner: "ops")
                if homebrew.isReady {
                    Brew("wget", version: .atLeast(minimum))
                    for name in removed { Brew(name).absent() }
                }
            }
        } else if removeTools {
            CommandLineTools().absent()
        }
    }
}

@MainActor
struct DeveloperToolsEngineTests {
    @Test func aFreshMacOnlyRepairsDriftAndOnlyRemovesExplicitTargets() async throws {
        let directory = try TemporaryDirectory()
        let clock = ManualClock()
        let app = DeveloperMac()
        let tools = FakeCLTSystem(catalog: [CLTVersion("26.4")!])
        let brew = FakeHomebrewSystem()
        brew.setLatest("wget", version: "1.2")
        try await withCLT(tools) { _ in
            try await withHomebrew(brew) { _ in
                let engine = Engine(app: app, resourceTypes: ResourceRecords.linkedTypes(),
                                    store: RecordStore(url: directory.recordsURL), clock: clock)
                let run = Task { await engine.run() }
                await eventually { engine.environment.brew[.formula("wget")].isReady }
                #expect(tools.installs == [CLTVersion("26.4")!])
                #expect(!tools.triggerPlaced)
                #expect(brew.ownersOnMac == ["ops"])
                #expect(brew.version("wget") == "1.2")
                let changed = brew.changes
                app.minimum = "1.1"
                engine.invalidate()
                await eventually {
                    let key = BrewStates.Key.formula("wget").id
                    return (engine.controllers[key]?.target.base as? BrewPackage)?.minimum == "1.1"
                        && engine.environment.brew[.formula("wget")].isReady
                }
                #expect(brew.changes == changed)
                brew.uninstallByHand("wget")
                clock.advance(by: .seconds(60))
                await eventually { brew.version("wget") == "1.2" && engine.environment.brew[.formula("wget")].isReady }
                #expect(brew.count(.brew(["install", "--formula", "wget"], "ops")) == 2)
                brew.setPackage("htop", version: "1", owner: "ops")
                app.removed = ["htop"]
                engine.invalidate()
                await eventually { engine.environment.brew[.formula("htop")].condition == .absent }
                #expect(brew.version("htop") == nil)
                app.manage = false
                engine.invalidate()
                await eventually { engine.environment.commandLineTools.condition == .paused }
                #expect(tools.installed != nil)
                #expect(engine.environment.homebrew.condition == .paused)
                #expect(engine.environment.brew[.formula("wget")].condition == .paused)
                app.removeTools = true
                engine.invalidate()
                await eventually { engine.environment.commandLineTools.condition == .absent }
                #expect(tools.installed == nil)
                #expect(brew.version("wget") == "1.2")
                #expect(brew.ownersOnMac == ["ops"])
                run.cancel()
                await run.value
            }
        }
    }
}
