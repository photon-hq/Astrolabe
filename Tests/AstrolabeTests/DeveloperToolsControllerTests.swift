import Foundation
import Testing
@testable import Astrolabe

private let toolsVersion = CLTVersion("26.4.1")!

@MainActor
private func withDeveloperTools(
    _ brew: FakeHomebrewSystem,
    clt: FakeCLTSystem = FakeCLTSystem(installed: toolsVersion),
    _ body: () async throws -> Void
) async throws {
    try await withCLT(clt) { _ in
        try await withHomebrew(brew) { _ in try await body() }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DeveloperToolsControllerTests {
    @Test func identitiesMatchTypedViewsAndLegacySnapshots() throws {
        let decoder = JSONDecoder()
        let package = try decoder.decode(BrewPackage.self, from: Data("""
            {"name":"homebrew/core/wget","type":"formula","minimum":"1.1","satisfied":false}
            """.utf8))
        #expect(package.id.rawValue == "brew:formula:wget")
        #expect(package.id == BrewStates.Key.formula("wget").id)
        #expect(package.id != BrewStates.Key.cask("wget").id)
        #expect(package == BrewPackage(name: "homebrew/core/wget", type: .formula, minimum: "1.1"))
        let homebrew = try decoder.decode(HomebrewInstall.self, from: Data(#"{"owner":"ops","owners":["bob"]}"#.utf8))
        #expect(homebrew.id.rawValue == "homebrew")
        #expect(homebrew == HomebrewInstall(owner: "ops"))
        let tools = try decoder.decode(CommandLineToolsInstall.self, from: Data(#"{"isInstalled":true}"#.utf8))
        #expect(tools.id.rawValue == "commandLineTools")
        #expect(tools == CommandLineToolsInstall(minimum: nil))
    }

    @Test func checkingTheDeveloperPathIsReadOnlyAndRepairIsVerified() async throws {
        let clt = FakeCLTSystem(installed: toolsVersion)
        clt.validSelection = false
        let tools = CommandLineToolsInstall(minimum: nil)
        try await withCLT(clt) { _ async throws in
            #expect(try await tools.satisfied() == .drifted(reason: "Invalid developer path"))
            #expect(clt.calls == [.installedVersion, .selectionIsValid])
            #expect(try await tools.rollout() == .satisfied)
            #expect(clt.count(.ensureSelected) == 1)
            #expect(clt.count(.list) == 0)
            clt.validSelection = false
            clt.selectionDoesNotTake()
            #expect(try await tools.rollout() == .drifted(reason: "Invalid developer path"))
            clt.fail(.selectionIsValid)
            await #expect(throws: FakeCLTSystem.FakeError.self) { try await tools.satisfied() }
            #expect(clt.count(.ensureSelected) == 2)
        }
    }

    @Test func catalogRefreshAndInstallationAreSeparateFromChecks() async throws {
        let newer = CLTVersion("26.5")!
        let clt = FakeCLTSystem(installed: toolsVersion, catalog: [newer])
        let tools = CommandLineToolsInstall(minimum: newer)
        try await withCLT(clt) { _ async throws in
            let catalog = CommandLineToolsCatalog()
            #expect(try await catalog.satisfied() == .drifted(reason: "Command Line Tools catalog refresh due"))
            #expect(try await tools.satisfied() == .drifted(reason: "Command Line Tools are below the minimum"))
            #expect(clt.count(.placeTrigger) == 0)
            clt.fail(.list)
            await #expect(throws: FakeCLTSystem.FakeError.self) { try await catalog.rollout() }
            #expect(!clt.triggerPlaced)
            #expect(try await catalog.rollout() == .satisfied)
            #expect(clt.installs.isEmpty)
            #expect(try await tools.rollout() == .satisfied)
            #expect(try await tools.satisfied() == .satisfied)
            #expect(clt.installs == [newer])
            #expect(clt.count(.ensureSelected) == 0)
            #expect(clt.count(.placeTrigger) == clt.count(.removeTrigger))
        }
    }

    @Test func missingToolsRequireRealInstallationEvidence() async throws {
        let clt = FakeCLTSystem(catalog: [toolsVersion])
        clt.installDoesNotTake()
        let tools = CommandLineToolsInstall(minimum: nil)
        try await withCLT(clt) { _ async throws in
            #expect(try await tools.satisfied() == .drifted(reason: "Command Line Tools are missing"))
            await #expect(throws: CLTError.self) { try await tools.rollout() }
            #expect(clt.count(.ensureSelected) == 0)
            #expect(!clt.triggerPlaced)
        }
    }

    @Test func aFreshCatalogCanBeRecheckedWithoutAnotherListing() async throws {
        let clt = FakeCLTSystem(installed: toolsVersion)
        try await withCLT(clt) { _ in
            try await ResourceContext.$cache.withValue(ObservationCache()) { () async throws in
                let catalog = CommandLineToolsCatalog()
                #expect(try await catalog.satisfied() == .drifted(reason: "Command Line Tools catalog refresh due"))
                #expect(try await catalog.rollout() == .satisfied)
                #expect(try await catalog.satisfied() == .satisfied)
                #expect(clt.count(.list) == 1)
                #expect(clt.count(.placeTrigger) == 1)
                #expect(!clt.triggerPlaced)
            }
        }
    }

    @Test func standaloneRemovalIsIdempotentAndDoesNotChangeTheSelection() async throws {
        let clt = FakeCLTSystem(installed: toolsVersion)
        try await withCLT(clt) { _ in
            let tools = CommandLineToolsInstall(minimum: nil)
            try await tools.remove()
            try await tools.remove()
            #expect(clt.installed == nil)
            #expect(clt.calls == [.removalState, .removeStandalone, .removalState, .forgetStaleReceipts, .removalState, .removalState])
            #expect(clt.validSelection)
            clt.setInstalled(toolsVersion)
            clt.deleteFiles()
            try await tools.remove()
            #expect(clt.count(.removeStandalone) == 1)
            #expect(clt.count(.forgetStaleReceipts) == 2)
        }
    }

    @Test func standaloneRemovalExcludesLinksForeignTreesAndXcode() {
        var folder = stat()
        folder.st_mode = S_IFDIR | 0o755
        var git = stat()
        git.st_mode = S_IFREG | 0o755
        var link = stat()
        link.st_mode = S_IFLNK | 0o755
        let entries = ["usr": folder, "Library": folder, "SDKs": folder]
        #expect(SoftwareUpdateCLT.allowsRemoval(directory: folder, git: git, entries: entries))
        #expect(!SoftwareUpdateCLT.allowsRemoval(directory: link, git: git, entries: entries))
        #expect(!SoftwareUpdateCLT.allowsRemoval(directory: folder, git: link, entries: entries))
        #expect(!SoftwareUpdateCLT.allowsRemoval(directory: folder, git: git, entries: ["usr": link]))
        #expect(!SoftwareUpdateCLT.allowsRemoval(directory: folder, git: git, entries: ["usr": folder, "Xcode.app": folder]))
        folder.st_uid = 501
        #expect(!SoftwareUpdateCLT.allowsRemoval(directory: folder, git: git, entries: entries))
    }

    @Test func standaloneRemovalRejectsAmbiguousOwnershipAndVerifiesAbsence() async throws {
        let receipt = "pkgid: com.apple.pkg.CLTools_Executables"
        #expect(SoftwareUpdateCLT.ownsGit(receipt))
        #expect(!SoftwareUpdateCLT.ownsGit("pkgid: com.apple.pkg.Xcode"))
        #expect(!SoftwareUpdateCLT.ownsGit("\(receipt)\npkgid: com.apple.pkg.Xcode"))
        let tools = CommandLineToolsInstall(minimum: nil)
        let unsafe = FakeCLTSystem(installed: toolsVersion)
        unsafe.refuseRemoval()
        try await withCLT(unsafe) { _ in
            await #expect(throws: CLTError.self) { try await tools.remove() }
            #expect(unsafe.calls == [.removalState])
        }
        let remains = FakeCLTSystem(installed: toolsVersion)
        remains.removalDoesNotTake()
        try await withCLT(remains) { _ in
            await #expect(throws: CLTError.self) { try await tools.remove() }
            #expect(remains.installed == toolsVersion)
            #expect(remains.count(.removalState) == 2)
            #expect(remains.count(.forgetStaleReceipts) == 0)
        }
    }

    @Test func homebrewOnlyNeedsToolsForRepairs() async throws {
        let clt = FakeCLTSystem()
        let brew = FakeHomebrewSystem(owner: "ops")
        let homebrew = HomebrewInstall(owner: "ops")
        try await withDeveloperTools(brew, clt: clt) { () async throws in
            #expect(try await homebrew.satisfied() == .satisfied)
            #expect(clt.calls.isEmpty)
            brew.inPaths = false
            #expect(try await homebrew.satisfied() == HomebrewInstaller.missingTools)
            #expect(try await homebrew.rollout() == HomebrewInstaller.missingTools)
            #expect(brew.changes.isEmpty)
            clt.setInstalled(toolsVersion)
            #expect(try await homebrew.satisfied() == HomebrewInstaller.missingTools)
            clt.validSelection = true
            #expect(try await homebrew.satisfied() == .drifted(reason: "Homebrew PATH configuration differs"))
            #expect(brew.changes.isEmpty)
            #expect(try await homebrew.rollout() == .satisfied)
            #expect(brew.changes == [.addToPaths])
        }
    }

    @Test func inProgressToolsMustFinishBeforeHomebrewCanRepair() async throws {
        let clt = FakeCLTSystem(catalog: [toolsVersion])
        let brew = FakeHomebrewSystem()
        clt.hold(.install)
        try await withDeveloperTools(brew, clt: clt) {
            let install = Task { try await CommandLineToolsInstall(minimum: nil).rollout() }
            defer { clt.release(.install) }
            let deadline = ContinuousClock.now + .seconds(2)
            while clt.installs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(clt.installs == [toolsVersion])
            let reads = clt.count(.installedVersion)
            let homebrew = Task { try await HomebrewInstall(owner: "ops").rollout() }
            try await Task.sleep(for: .milliseconds(20))
            #expect(clt.count(.installedVersion) == reads)
            #expect(brew.changes.isEmpty)
            clt.release(.install)
            #expect(try await install.value == .satisfied)
            #expect(try await homebrew.value == .satisfied)
            #expect(brew.installs == ["ops"])
        }
    }

    @Test func ownerExecutionAndPATHMustAllBeVerified() async throws {
        let brew = FakeHomebrewSystem()
        let homebrew = HomebrewInstall(owner: "ops")
        try await withDeveloperTools(brew) { () async throws in
            await #expect(throws: HomebrewError.ownerIsRoot("root")) { try await HomebrewInstall(owner: "root").satisfied() }
            #expect(try await homebrew.satisfied() == .drifted(reason: "Homebrew is missing"))
            #expect(brew.changes.isEmpty)
            #expect(try await homebrew.rollout() == .satisfied)
            #expect(brew.changes == [.createPrefix, .reown("ops"), .runInstallScript("ops"), .addToPaths])
            brew.addFormula("jq", owner: "bob")
            #expect(try await homebrew.satisfied() == .drifted(reason: "Homebrew ownership differs"))
            #expect(try await homebrew.rollout() == .satisfied)
            #expect(brew.ownersOnMac == ["ops"])
            brew.brewRuns = false
            #expect(try await homebrew.satisfied() == .drifted(reason: "Homebrew cannot run as its owner"))
            #expect(try await homebrew.rollout() == .drifted(reason: "Homebrew cannot run as its owner"))
            #expect(brew.installs == ["ops"])
            brew.fail(.brewVersion)
            await #expect(throws: FakeHomebrewSystem.FakeError.self) { try await homebrew.satisfied() }
        }
    }

    @Test func packagesUseAnExistingOwnerMatchByTypeAndShortNameAndRespectFloors() async throws {
        let brew = FakeHomebrewSystem(owner: "bob")
        brew.setPackage("tool", version: "1.2", owner: "bob")
        try await withDeveloperTools(brew) {
            let installed = BrewPackage(name: "user/tap/tool", type: .formula, minimum: "1.1")
            #expect(try await installed.satisfied() == .satisfied)
            #expect(try await installed.rollout() == .satisfied)
            #expect(brew.changes.isEmpty)
            let newer = BrewPackage(name: "user/tap/tool", type: .formula, minimum: "1.3")
            brew.setLatest("tool", version: "1.4")
            #expect(try await newer.satisfied() == .drifted(reason: "Installed version is below the minimum"))
            #expect(try await newer.rollout() == .satisfied)
            let cask = BrewPackage(name: "tool", type: .cask, minimum: nil)
            #expect(try await cask.satisfied() == .drifted(reason: "Package is missing"))
            #expect(try await cask.rollout() == .satisfied)
            try await installed.remove()
            try await installed.remove()
            #expect(try await cask.satisfied() == .satisfied)
            #expect(brew.changes == [
                .brew(["upgrade", "--formula", "user/tap/tool"], "bob"),
                .brew(["install", "--cask", "tool"], "bob"),
                .brew(["uninstall", "--formula", "tool"], "bob"),
            ])
        }
    }

    @Test func unknownVersionsFailedScansAndUnsafeNamesNeverWrite() async throws {
        let brew = FakeHomebrewSystem(owner: "ops")
        brew.setPackage("tool", version: "HEAD-abcdef", owner: "ops")
        let tool = BrewPackage(name: "tool", type: .formula, minimum: "1.2")
        try await withDeveloperTools(brew) {
            await #expect(throws: BrewError.uncomparableVersion) { try await tool.satisfied() }
            await #expect(throws: BrewError.uncomparableVersion) { try await tool.rollout() }
            let badFloor = BrewPackage(name: "missing", type: .formula, minimum: "latest")
            await #expect(throws: BrewError.uncomparableVersion) { try await badFloor.rollout() }
            brew.fail(.packages)
            await #expect(throws: FakeHomebrewSystem.FakeError.self) { try await tool.satisfied() }
            for name in ["--zap", "../tap/tool", "/tmp/tool", "user/tap/--force", "tool\n--force"] {
                let invalid = BrewPackage(name: name, type: .formula, minimum: nil)
                await #expect(throws: BrewError.invalidName) { try await invalid.remove() }
            }
            #expect(brew.changes.isEmpty)
        }
    }

    @Test func unavailableHomebrewBlocksRepairAndAmbiguousOwnershipPreventsRemoval() async throws {
        let brew = FakeHomebrewSystem()
        let tool = BrewPackage(name: "tool", type: .formula, minimum: "2")
        try await withDeveloperTools(brew) {
            #expect(try await tool.satisfied() == .blocked(reason: "Homebrew is missing"))
            #expect(try await tool.rollout() == .blocked(reason: "Homebrew is missing"))
            try await tool.remove()
            brew.setInstalled(owner: "ops")
            brew.addFormula("tool", owner: "bob")
            #expect(try await tool.satisfied() == .blocked(reason: "Homebrew needs one non-root owner"))
            await #expect(throws: BrewError.self) { try await tool.remove() }
            #expect(brew.changes.isEmpty)
        }
    }

    @Test func commandSuccessWithoutAPackageChangeIsNotReadinessOrAbsence() async throws {
        let brew = FakeHomebrewSystem(owner: "ops")
        brew.brewDoesNotTake()
        let tool = BrewPackage(name: "tool", type: .formula, minimum: nil)
        try await withDeveloperTools(brew) { () async throws in
            #expect(try await tool.rollout() == .drifted(reason: "Package is missing"))
            brew.addFormula("tool", owner: "ops")
            await #expect(throws: BrewError.didNotUninstall) { try await tool.remove() }
        }
    }

    @Test func packageCommandsAreSerializedAndVerificationDoesNotRescanThePrefix() async throws {
        let brew = FakeHomebrewSystem(owner: "ops")
        try await withDeveloperTools(brew) {
            async let one = BrewPackage(name: "one", type: .formula, minimum: nil).rollout()
            async let two = BrewPackage(name: "two", type: .cask, minimum: nil).rollout()
            let results = try await [one, two]
            #expect(results == [.satisfied, .satisfied])
            #expect(brew.maxRunning == 1)
            #expect(brew.count(.packages) == 0)
            #expect(brew.count(.packageVersion("one", .formula)) == 2)
            #expect(brew.count(.packageVersion("two", .cask)) == 2)
        }
    }

    @Test func packageChecksShareScansAndWritesInvalidateThem() async throws {
        let brew = FakeHomebrewSystem(owner: "ops")
        let one = BrewPackage(name: "one", type: .formula, minimum: nil)
        let two = BrewPackage(name: "two", type: .cask, minimum: nil)
        try await withDeveloperTools(brew) {
            try await ResourceContext.$cache.withValue(ObservationCache()) { () async throws in
                #expect(try await one.satisfied() == .drifted(reason: "Package is missing"))
                #expect(try await two.satisfied() == .drifted(reason: "Package is missing"))
                #expect(brew.count(.packages) == 1)
                #expect(brew.count(.owners) == 1)
                #expect(try await one.rollout() == .satisfied)
                #expect(try await one.satisfied() == .satisfied)
                #expect(brew.count(.packages) == 2)
                try await one.remove()
                #expect(try await one.satisfied() == .drifted(reason: "Package is missing"))
                #expect(brew.count(.packages) == 3)
            }
        }
    }

    @Test func dryRunNeverCreatesATriggerOrInvokesBrew() async throws {
        let clt = FakeCLTSystem(installed: toolsVersion)
        let brew = FakeHomebrewSystem(owner: "ops")
        try await withDeveloperTools(brew, clt: clt) {
            try await ResourceContext.$isDryRun.withValue(true) { () async throws in
                let catalog = CommandLineToolsCatalog()
                let latest = CommandLineToolsInstall(minimum: nil, waitingForCatalog: true)
                #expect(try await catalog.satisfied() == .blocked(reason: "Command Line Tools catalog unverified in dry run"))
                #expect(try await latest.satisfied() == .blocked(reason: "Latest Command Line Tools version unverified"))
                let homebrew = HomebrewInstall(owner: "ops")
                #expect(try await homebrew.satisfied() == .blocked(reason: "Homebrew execution unverified in dry run"))
                #expect(clt.calls == [.installedVersion, .selectionIsValid])
                #expect(brew.calls == [.owners])
            }
        }
    }
}
