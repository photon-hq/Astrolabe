import Foundation
import Testing
@testable import Astrolabe

/// A throwaway Homebrew prefix: `Cellar/<formula>/<version>/…`, `Caskroom/<token>/<version>/…`,
/// and `opt/<formula>` links.
private struct BrewPrefixFixture: ~Copyable {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("astrolabe-brew-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func packages() throws -> BrewPackages { try BrewScan.packages(prefix: path) }

    /// `<root>/<name>/<version>/` holding one file: the shape brew leaves behind.
    func installed(_ name: String, version: String, cask: Bool = false) throws {
        try file(cask ? "Caskroom" : "Cellar", name, version, "INSTALL_RECEIPT.json")
    }

    /// `opt/<name>` pointing at a keg, the way `brew link` does for the current version.
    func linked(_ name: String, version: String) throws {
        try emptyDirectory("opt")
        try FileManager.default.createSymbolicLink(atPath: "\(path)/opt/\(name)", withDestinationPath: "../Cellar/\(name)/\(version)")
    }

    func emptyDirectory(_ components: String...) throws {
        try FileManager.default.createDirectory(atPath: ([path] + components).joined(separator: "/"), withIntermediateDirectories: true)
    }

    /// An empty file, with the directories above it.
    func file(_ components: String...) throws {
        let file = ([path] + components).joined(separator: "/")
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: file))
    }

    /// `chmod` of a directory under the prefix.
    func setMode(_ mode: mode_t, _ components: String...) {
        chmod(([path] + components).joined(separator: "/"), mode)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct BrewTests {
    // MARK: - Names

    struct Names {
        @Test func aTapQualifiedNameIsShortened() {
            #expect(BrewName.short("cloudflare/cloudflare/cloudflared") == "cloudflared")
            #expect(BrewName.short("wget") == "wget")
            #expect(BrewName.short(BrewName.short("cloudflare/cloudflare/cloudflared")) == "cloudflared")
        }

        @Test func everyCommandNamesTheType() {
            #expect(Brew.PackageType.formula.flag == "--formula")
            #expect(Brew.PackageType.cask.flag == "--cask")
        }

        @Test func aVersionsFloorIsItsMinimum() {
            #expect(Brew.Version.installed.minimum == nil)
            #expect(Brew.Version.atLeast("1.102.0").minimum == "1.102.0")
        }
    }

    // MARK: - Scan

    struct Scan {
        @Test func populatedKegsCount() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("wget", version: "1.25.0")
            try prefix.installed("ghostty", version: "1.2.3", cask: true)
            #expect(try prefix.packages() == BrewPackages(formulae: ["wget": "1.25.0"], casks: ["ghostty": "1.2.3"]))
        }

        /// An interrupted uninstall leaves `Cellar/<name>` behind with no version, and `brew list`
        /// says it isn't installed. An empty keg is the same one level down.
        @Test func anEmptyCellarEntryOrKegDoesNotCount() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.emptyDirectory("Cellar", "codex")
            try prefix.emptyDirectory("Cellar", "wget", "1.25.0")
            #expect(try prefix.packages() == BrewPackages())
        }

        /// `.metadata` holds a cask's install receipts and outlives `brew uninstall`.
        @Test func aCaskWithOnlyMetadataDoesNotCount() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.file("Caskroom", "ghostty", ".metadata", "1.2.3", "receipt.json")
            #expect(try prefix.packages() == BrewPackages())
        }

        @Test func aStrayFileAtAnyLevelIsSkipped() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("wget", version: "1.25.0")
            try prefix.file("Cellar", ".DS_Store")
            try prefix.file("Cellar", "README")
            try prefix.file("Cellar", "wget", "notes")
            try prefix.file("Cellar", "jq", "1.7")
            try prefix.file("Caskroom", "stray")
            #expect(try prefix.packages() == BrewPackages(formulae: ["wget": "1.25.0"]))
        }

        /// With two kegs side by side, `opt/<name>` is what brew runs, even when it isn't the
        /// highest, as after an interrupted upgrade.
        @Test func theOptLinkWinsOverTheHighestKeg() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("tailscale", version: "1.98.1")
            try prefix.installed("tailscale", version: "1.104.1")
            try prefix.linked("tailscale", version: "1.98.1")
            #expect(try prefix.packages().version(of: "tailscale", type: .formula) == "1.98.1")
        }

        @Test func withoutALinkTheHighestKegWins() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("tailscale", version: "1.98.10")
            try prefix.installed("tailscale", version: "1.102.0")
            try prefix.installed("tailscale", version: "1.100.0")
            #expect(try prefix.packages().version(of: "tailscale", type: .formula) == "1.102.0")
        }

        /// A link to a keg that was removed must not report a version that isn't installed.
        @Test func aDanglingLinkFallsBackToTheHighestKeg() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("tailscale", version: "1.104.1")
            try prefix.linked("tailscale", version: "1.98.1")
            #expect(try prefix.packages().version(of: "tailscale", type: .formula) == "1.104.1")
        }

        @Test func anUnparseableKegIsReportedOnlyWhenNothingParses() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("wget", version: "HEAD-abc1234")
            try prefix.installed("jq", version: "HEAD-def5678")
            try prefix.installed("jq", version: "1.7")
            try prefix.installed("chrome", version: "latest", cask: true)
            #expect(try prefix.packages() == BrewPackages(
                formulae: ["wget": "HEAD-abc1234", "jq": "1.7"], casks: ["chrome": "latest"]
            ))
        }

        @Test func casksAndFormulaeDoNotCrossMatch() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("codex", version: "0.143.0", cask: true)
            try prefix.emptyDirectory("Cellar", "codex")
            let packages = try prefix.packages()
            #expect(packages.version(of: "codex", type: .cask) == "0.143.0")
            #expect(packages.version(of: "codex", type: .formula) == nil)
        }

        @Test func aMissingPrefixCellarOrCaskroomIsEmpty() throws {
            #expect(try BrewScan.packages(prefix: "/nonexistent-\(UUID().uuidString)") == BrewPackages())
            let prefix = try BrewPrefixFixture()
            #expect(try prefix.packages() == BrewPackages())
            try prefix.installed("wget", version: "1.25.0")
            #expect(try prefix.packages() == BrewPackages(formulae: ["wget": "1.25.0"]))
        }

        /// Never "nothing installed" for a read that failed. Root reads anything.
        @Test(.enabled(if: getuid() != 0)) func anUnreadableDirectoryThrows() throws {
            let prefix = try BrewPrefixFixture()
            try prefix.installed("wget", version: "1.25.0")
            prefix.setMode(0, "Cellar", "wget")
            defer { prefix.setMode(0o755, "Cellar", "wget") }
            #expect(throws: POSIXError.self) { try prefix.packages() }

            prefix.setMode(0o755, "Cellar", "wget")
            prefix.setMode(0, "Cellar")
            defer { prefix.setMode(0o755, "Cellar") }
            #expect(throws: POSIXError.self) { try prefix.packages() }
        }
    }

    // MARK: - BrewVersion

    struct Versions {
        @Test(arguments: [
            ("1.104.1", [1, 104, 1], 0),
            ("1.104.1_1", [1, 104, 1], 1),
            ("3.0", [3, 0], 0),
            ("2024.08.2", [2024, 8, 2], 0),
            ("1.2.3,456", [1, 2, 3, 456], 0),
        ])
        func parses(_ string: String, parts: [Int], revision: Int) throws {
            let version = try #require(BrewVersion(string))
            #expect(version.parts == parts)
            #expect(version.revision == revision)
            #expect(version.description == string)
        }

        /// A `HEAD-…` keg and a cask's `latest` have no order to compare, so they must not parse
        /// into one by accident.
        @Test(arguments: ["HEAD-abc1234", "latest", "", "1..2", "1.2.", "v1.2.3", "+1.2", "1.2_x"])
        func rejectsNonNumeric(_ string: String) {
            #expect(BrewVersion(string) == nil)
        }

        @Test func ordersNumericallyAndByRevision() throws {
            func v(_ string: String) throws -> BrewVersion { try #require(BrewVersion(string)) }
            // Numeric, not lexical: the 1.98 → 1.102 boundary is the one ENG-3621 depends on.
            #expect(try v("1.98.10") < v("1.102.0"))
            #expect(try v("1.102") == v("1.102.0"))
            #expect(try !(v("1.102") < v("1.102.0")) && !(v("1.102.0") < v("1.102")))
            #expect(try v("1.104.1_0") < v("1.104.1_1"))
            #expect(try v("1.104.1_9") < v("1.104.2"))
            #expect(try v("1.2.3,456") > v("1.2.3"))
        }
    }
}
