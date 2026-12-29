import CryptoKit
import Foundation
import Testing
@testable import Astrolabe

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct PkgControllerTests {
    private let repo = "org/tool"
    private let receipt = "com.example.tool"
    private let url = URL(string: "https://example.com/tool-1.pkg")!
    private let upgrade = URL(string: "https://example.com/tool-2.pkg")!
    private let paths = ReceiptPaths(files: ["/usr/local/bin/tool"], directories: ["/usr/local/bin"])
    private var package: FakePkgSystem.Package { .init(identifiers: [receipt], installs: [receipt: paths]) }
    private var tool: PkgInstall { PkgInstall(source: .url(url, name: "tool"), allowUntrusted: false) }

    private func github(_ tag: GitHubTag, token: GitHubToken? = nil, asset: GitHubAsset.Filter = .pkg) -> PkgInstall {
        PkgInstall(source: .gitHub(repo, tag: tag, asset: asset, token: token), allowUntrusted: false)
    }

    @Test func aLatestDeclarationAndExplicitAbsenceUseTheSameTypedKeyWithoutIO() async throws {
        let fake = FakePkgSystem()
        try await withPkg(fake) { _ async throws in
            let component = Pkg(.gitHub(repo, tag: .latest))
            let present = try #require(Flatten.resources(of: component).first)
            let absent = try #require(Flatten.resources(of: component.absent()).first)
            #expect(present.id.rawValue == "pkg:org/tool")
            #expect(absent.id == present.id)
            #expect(present.presence == .present)
            #expect(absent.presence == .absent)
            let observed = PkgStatus(isInstalled: true, installedTag: "v1", receipts: [receipt])
            var registry = StatusRegistry()
            _ = registry.update(present, .ready, ObservationValue(observed))
            let states = EnvironmentValues(registry: registry).pkg
            #expect(states[repo].status == observed)
            #expect(states[repo].isReady)
            #expect(states["other"].condition == .unknown)
            #expect(fake.calls.isEmpty)
        }
    }

    @Test func aReadNeverInstallsAndARepairVerifiesTheNewReceipts() async throws {
        let fake = FakePkgSystem()
        fake.serve(url, package)
        try await withPkg(fake) { _ async throws in
            #expect(tool.id.rawValue == "pkg:tool")
            #expect(try await tool.satisfied().pkgDrifted)
            #expect(fake.calls.isEmpty)
            #expect(try await tool.rollout() == .satisfied)
            let marker = try #require(fake.markerOnMac("tool"))
            #expect(marker.installation?.phase == .complete)
            #expect(marker.installation?.target.source == .url(url: url, name: "tool", sha256: nil))
            #expect(marker.receipts == [receipt])
            #expect(try JSONDecoder().decode(PkgMarker.self, from: JSONEncoder().encode(marker)) == marker)
            let changes = fake.changes
            #expect(try await tool.satisfied() == .satisfied)
            #expect(try await tool.rollout() == .satisfied)
            #expect(fake.changes == changes)
            for _ in 0..<2 {
                fake.forgetByHand(receipt)
                #expect(try await tool.satisfied().pkgDrifted)
                #expect(try await tool.rollout() == .satisfied)
            }
            #expect(fake.installs == 3)
            fake.fail(.receipts)
            await #expect(throws: FakePkgSystem.FakeError.self) { try await tool.satisfied() }
            #expect(fake.installs == 3)
        }
    }

    @Test func theTargetIncludesTheTagAndAssetButNotCredentialsOrStatus() async throws {
        let fake = FakePkgSystem()
        fake.publish(repo, tag: "v1", assets: ["tool.pkg": package])
        try await withPkg(fake) { _ async throws in
            #expect(try await github("v1").rollout() == .satisfied)
            let rotated = github("v1", token: .file("/nonexistent/token"))
            let original = github("v1")
            #expect(rotated.source.withoutToken == original.source)
            #expect(rotated == original)
            #expect(AnyResource(rotated) == AnyResource(original))
            #expect(try await rotated.satisfied() == .satisfied)
            #expect(try await rotated.rollout() == .satisfied)
            #expect(try await github("v2").satisfied().pkgDrifted)
            #expect(try await github("v1", asset: .filename("tool.pkg")).satisfied().pkgDrifted)
            #expect(fake.installs == 1)
            let data = try JSONEncoder().encode(rotated)
            #expect(!String(decoding: data, as: UTF8.self).contains("status"))
            #expect(try JSONDecoder().decode(PkgInstall.self, from: data) == rotated)
            let marker = try #require(fake.markerOnMac(repo))
            let saved = String(decoding: try JSONEncoder().encode(marker), as: UTF8.self)
            #expect(!saved.contains("token"))
            #expect(!saved.contains("hash"))
            #expect(marker.installation?.target.source == .gitHub(repo: repo, tag: "v1", asset: .pkg))
        }
    }

    @Test func checksumsAndSignaturePolicyAreCheckedBeforeInstallingAndOnTargetChanges() async throws {
        var unsigned = package
        unsigned.signed = false
        let fake = FakePkgSystem()
        fake.serve(url, unsigned)
        try await withPkg(fake) { _ async throws in
            let bad = PkgInstall(source: .url(url, name: "tool", sha256: "bad"), allowUntrusted: true)
            await #expect(throws: PkgError.self) { try await bad.rollout() }
            await #expect(throws: PkgError.untrusted(output: "Status: no signature")) { try await tool.rollout() }
            #expect(fake.changes.isEmpty)
            let sha = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
            let trusted = PkgInstall(source: .url(url, name: "tool", sha256: sha), allowUntrusted: false)
            let allowed = PkgInstall(source: .url(url, name: "tool", sha256: sha.uppercased()), allowUntrusted: true)
            #expect(try await allowed.rollout() == .satisfied)
            #expect(try await trusted.satisfied().pkgDrifted)
            #expect(try await bad.satisfied().pkgDrifted)
            #expect(fake.calls.contains(.install(allowUntrusted: true)))
            #expect(fake.workDirectories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    @Test func credentialsInAURLCannotBePersistedOrPrinted() throws {
        let url = URL(string: "https://example.com/tool.pkg?token=redacted")!
        let pkg = PkgInstall(source: .url(url, name: "tool"), allowUntrusted: false)
        #expect(throws: PkgError.credentialedURL) { try JSONEncoder().encode(pkg) }
        #expect(!PkgError.downloadFailed(url: url.absoluteString, status: 403).description.contains("token"))
    }

    @Test func aLegacyMarkerNeedsAnExactResolvedMatchAndReceipts() async throws {
        let fake = FakePkgSystem()
        fake.preinstall(receipt, paths)
        fake.setLatest(repo, "v1")
        let hash = Hash.of(PkgInstall.kind, "gitHub", repo, "v1", "pkg", false)
        let json = #"{"key":"org/tool","hash":"\#(hash)","receipts":["com.example.tool"],"installedAt":"2026-01-01T00:00:00Z"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        fake.setMarker(try decoder.decode(PkgMarker.self, from: Data(json.utf8)))
        try await withPkg(fake) { _ async throws in
            #expect(try await github(.latest).satisfied() == .satisfied)
            #expect(try await github("v2").satisfied().pkgBlocked)
            await #expect(throws: PkgError.unsafeOwnership) { try await github("v2").remove() }
            fake.setMarker(PkgMarker(key: repo, hash: "", receipts: [receipt], installedAt: fake.wallClock))
            #expect(try await github("v1").satisfied().pkgBlocked)
            fake.setMarker(PkgMarker(key: repo, hash: hash, receipts: [], installedAt: fake.wallClock))
            #expect(try await github("v1").satisfied().pkgBlocked)
            await #expect(throws: PkgError.unsafeOwnership) { try await github("v1").remove() }
            #expect(fake.changes.isEmpty)
        }
    }

    @Test func aReceiptlessInstallIsNotReadyAndIsNeverBlindlyRetriedOrRemoved() async throws {
        let fake = FakePkgSystem()
        fake.serve(url, .init(identifiers: [], installs: [:]))
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout().pkgBlocked)
            #expect(fake.markerOnMac("tool")?.installation?.phase == .unverified)
            #expect(try await tool.satisfied().pkgBlocked)
            #expect(try await tool.rollout().pkgBlocked)
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            #expect(fake.installs == 1)
            #expect(fake.markerOnMac("tool") != nil)
        }
    }

    @Test func aCoincidentUnrelatedReceiptIsNotProofOfInstallation() async throws {
        let fake = FakePkgSystem()
        fake.serve(url, .init(identifiers: [receipt], installs: ["another.package": paths]))
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout().pkgBlocked)
            #expect(fake.markerOnMac("tool")?.receipts == [])
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            #expect(try fake.receipts().contains("another.package"))
        }
    }

    @Test func aMalformedMarkerBlocksOwnershipChangesAndRemainsOnDisk() throws {
        let directory = try TemporaryDirectory()
        let folder = directory.url.appendingPathComponent("pkg")
        let system = InstallerPkgSystem(markerDirectory: folder, receiptDirectories: [])
        let marker = PkgMarker(key: repo, hash: "legacy", receipts: [receipt], installedAt: Date(timeIntervalSince1970: 123))
        try system.writeMarker(marker)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("org%2Ftool.json").path))
        #expect(try system.marker(repo) == marker)
        #expect(try system.markers() == [marker])
        let broken = folder.appendingPathComponent("broken.json")
        try Data("invalid".utf8).write(to: broken)
        #expect(throws: (any Error).self) { try system.markers() }
        #expect(try Data(contentsOf: broken) == Data("invalid".utf8))
        try system.deleteMarker(repo)
        try system.deleteMarker(repo)
        #expect(try system.marker(repo) == nil)
    }

    @Test func anInterruptedInstallationRetainsOwnershipButNeverClaimsSuccess() async throws {
        let fake = FakePkgSystem()
        fake.serve(url, package)
        fake.fail(.afterInstall)
        try await withPkg(fake) { _ async throws in
            await #expect(throws: FakePkgSystem.FakeError.self) { try await tool.rollout() }
            #expect(fake.markerOnMac("tool")?.installation?.phase == .interrupted)
            #expect(fake.markerOnMac("tool")?.receipts == [receipt])
            #expect(try await tool.satisfied().pkgDrifted)
        }
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout() == .satisfied)
            #expect(fake.installs == 2)
        }
    }

    @Test func interruptedUpgradeCleanupResumesWithoutReinstallingOrDeletingSharedFiles() async throws {
        let fake = FakePkgSystem()
        let shared = "/usr/local/bin/shared"
        let next = PkgInstall(source: .url(upgrade, name: "tool"), allowUntrusted: false)
        fake.serve(url, .init(identifiers: [receipt], installs: [receipt: ReceiptPaths(files: [shared, "/usr/local/bin/old"])]))
        fake.serve(upgrade, .init(identifiers: ["new"], installs: ["new": ReceiptPaths(files: [shared, "/usr/local/bin/new"])]))
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout() == .satisfied)
            #expect(try await next.satisfied().pkgDrifted)
            fake.fail(.forget)
            await #expect(throws: FakePkgSystem.FakeError.self) { try await next.rollout() }
            #expect(fake.markerOnMac("tool")?.installation?.phase == .forgetting(receipts: [receipt]))
            #expect(try await next.satisfied().pkgDrifted)
        }
        try await withPkg(fake) { _ async throws in
            #expect(try await next.rollout() == .satisfied)
            #expect(fake.filesOnMac == [shared, "/usr/local/bin/new"])
            #expect(fake.receiptIDs == ["new"])
            #expect(fake.installs == 2)
            #expect(!fake.calls.contains(.deleteFile(shared)))
            #expect(fake.calls.filter { $0 == .deleteFile("/usr/local/bin/old") }.count == 1)
        }
    }

    @Test func explicitRemovalIsIdempotentAndProtectsUnmanagedReceipts() async throws {
        let fake = FakePkgSystem()
        let daemon = "/Library/LaunchDaemons/tool.plist"
        let shared = "/usr/local/bin/shared"
        fake.preinstall("optional", ReceiptPaths(files: [shared]))
        fake.serve(url, .init(identifiers: [receipt, "optional"], installs: [
            receipt: ReceiptPaths(files: [shared, daemon], directories: ["/Library/LaunchDaemons", "/usr/local/bin"]),
        ]))
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout() == .satisfied)
            #expect(fake.markerOnMac("tool")?.receipts == [receipt])
            fake.fail(.forget)
            await #expect(throws: FakePkgSystem.FakeError.self) { try await tool.remove() }
            #expect(fake.markerOnMac("tool")?.installation?.phase == .forgetting(receipts: [receipt]))
            #expect(try await tool.satisfied().pkgDrifted)
            try await tool.remove()
            #expect(fake.markerOnMac("tool") == nil)
            #expect(fake.receiptIDs == ["optional"])
            #expect(fake.filesOnMac == [shared])
            #expect(fake.directoriesOnMac == ["/Library/LaunchDaemons", "/usr/local/bin"])
            let bootout = try #require(fake.calls.firstIndex(of: .bootout(daemon, agent: false)))
            let deletion = try #require(fake.calls.firstIndex(of: .deleteFile(daemon)))
            #expect(bootout < deletion)
            #expect(fake.calls.filter { $0 == .deleteFile(daemon) }.count == 1)
            let changes = fake.changes
            try await tool.remove()
            #expect(fake.changes == changes)
        }
    }

    @Test func aReplacedOrMissingReceiptNeverAuthorizesRemoval() async throws {
        let fake = FakePkgSystem()
        fake.serve(url, package)
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout() == .satisfied)
            let changes = fake.changes
            fake.forgetByHand(receipt)
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            fake.preinstall(receipt, ReceiptPaths(files: ["/usr/local/bin/replacement"]))
            #expect(try await tool.satisfied().pkgBlocked)
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            #expect(fake.changes == changes)
        }
    }

    @Test func removalRefusesOverlappingOwnershipAndUnsafeReceiptPathsBeforeWrites() async throws {
        let fake = FakePkgSystem()
        let unsafe = ReceiptPaths(files: ["/usr/local/bin/../other"])
        fake.serve(url, .init(identifiers: [receipt], installs: [receipt: unsafe]))
        try await withPkg(fake) { _ async throws in
            #expect(try await tool.rollout() == .satisfied)
            let changes = fake.changes
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            #expect(fake.changes == changes)
            fake.setMarker(PkgMarker(key: "other", hash: "legacy", receipts: [receipt], installedAt: fake.wallClock))
            let calls = fake.calls
            await #expect(throws: PkgError.unsafeOwnership) { try await tool.remove() }
            #expect(fake.calls == calls)
        }
    }

    @Test func concurrentLatestQueriesKeepBothCacheEntries() async throws {
        let fake = FakePkgSystem()
        fake.setLatest(repo, "v1")
        fake.setLatest("org/other", "v2")
        let first = github(.latest)
        let second = PkgInstall(source: .gitHub("org/other", tag: .latest, asset: .filename("other.pkg")), allowUntrusted: false)
        try await withPkg(fake) { _ async throws in
            async let a = first.satisfied()
            async let b = second.satisfied()
            let results = try await [a, b]
            #expect(results.allSatisfy { $0.pkgDrifted })
            #expect(Set(fake.savedLatestTags.values.map(\.tag)) == ["v1", "v2"])
            #expect(Set(fake.savedLatestTags.keys.compactMap(\.options.asset)) == [.pkg, .filename("other.pkg")])
            #expect(fake.changes.isEmpty)
        }
    }

    @Test func latestRetriesAfterFiveMinutesRefreshesHourlyAndSurvivesAnOutage() async throws {
        let fake = FakePkgSystem()
        fake.setLatest(repo, "v1")
        fake.publish(repo, tag: "v1", assets: ["tool.pkg": package])
        fake.publish(repo, tag: "v2", assets: ["tool.pkg": package])
        fake.fail(.latestTag)
        let latest = github(.latest)
        try await withPkg(fake) { _ async throws in
            await #expect(throws: PkgError.unresolvedTag(repo: repo)) { try await latest.satisfied() }
            fake.wallClock += 299
            await #expect(throws: PkgError.unresolvedTag(repo: repo)) { try await latest.satisfied() }
            #expect(fake.latestChecks(repo) == 1)
            #expect(fake.changes.isEmpty)
            fake.wallClock += 1
            #expect(try await latest.satisfied().pkgDrifted)
            #expect(try await latest.rollout() == .satisfied)
            #expect(fake.savedLatestTags.keys.first?.options.asset == .pkg)
            fake.setLatest(repo, "v2")
            fake.wallClock += 3599
            #expect(try await latest.satisfied() == .satisfied)
            #expect(fake.latestChecks(repo) == 2)
            fake.wallClock += 1
            #expect(try await latest.satisfied().pkgDrifted)
            #expect(try await latest.rollout() == .satisfied)
            #expect(fake.markerOnMac(repo)?.installation?.target.tag == "v2")
            #expect(fake.installs == 2)
        }
        fake.wallClock += 3600
        fake.fail(.latestTag)
        try await withPkg(fake) { _ async throws in
            #expect(try await latest.satisfied() == .satisfied)
            #expect(try await latest.satisfied() == .satisfied)
            #expect(fake.latestChecks(repo) == 4)
            try await latest.remove()
            #expect(fake.latestChecks(repo) == 4)
            #expect(fake.receiptIDs.isEmpty)
        }
    }

    @Test func dryRunResolvesLatestWithoutWritingCacheOrTouchingTheMachine() async throws {
        let fake = FakePkgSystem()
        fake.setLatest(repo, "v1")
        try await withPkg(fake) { _ async throws in
            try await ResourceContext.$isDryRun.withValue(true) { () async throws in
                let latest = github(.latest)
                #expect(try await latest.satisfied().pkgDrifted)
                await #expect(throws: PkgError.dryRun) { try await tool.rollout() }
                await #expect(throws: PkgError.dryRun) { try await tool.remove() }
                #expect(fake.latestChecks(repo) == 1)
                #expect(fake.savedLatestTags.isEmpty)
                #expect(fake.changes.isEmpty)
                #expect(fake.workDirectories.isEmpty)
            }
        }
    }
}

private extension Satisfaction {
    var pkgDrifted: Bool {
        if case .drifted = self { true } else { false }
    }

    var pkgBlocked: Bool {
        if case .blocked = self { true } else { false }
    }
}
