import Foundation
import Testing
@testable import Astrolabe

private let toolLatest = LatestTagQuery(repo: "org/tool", token: nil, options: GitHubReleases.Options(asset: .pkg))

private func release(
    _ id: Int, _ tag: String, prerelease: Bool = false, draft: Bool = false, published: String? = nil, assets: [String] = ["tool.pkg"]
) -> GitHubRelease {
    GitHubRelease(
        id: id, tagName: tag,
        assets: assets.map {
            GitHubAsset(name: $0, apiURL: URL(string: "https://api.example.com/\($0)")!, downloadURL: URL(string: "https://example.com/\($0)")!)
        },
        prerelease: prerelease, draft: draft,
        createdAt: published ?? String(format: "2026-01-%02dT00:00:00Z", id), publishedAt: published
    )
}

@Suite(.timeLimit(.minutes(1)))
struct PkgTests {
    struct OnDisk {
        @Test func receiptsAreThePlistNamesInEveryDatabase() throws {
            let directory = try TemporaryDirectory()
            let first = directory.url.appendingPathComponent("a").path
            let second = directory.url.appendingPathComponent("b").path
            for path in [first, second] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
            for name in ["com.a.plist", "com.a.bom", "com.b.plist"] { FileManager.default.createFile(atPath: "\(first)/\(name)", contents: Data()) }
            FileManager.default.createFile(atPath: "\(second)/com.apple.pkg.Core.plist", contents: Data())
            let system = InstallerPkgSystem(markerDirectory: directory.url, receiptDirectories: [first, second, "/nonexistent"])
            #expect(try system.receipts() == ["com.a", "com.b", "com.apple.pkg.Core"])
        }

        @Test func joinNeverStandardizes() {
            #expect(InstallerPkgSystem.join(["/", "usr/local", "bin/tool"]) == "/usr/local/bin/tool")
            #expect(InstallerPkgSystem.join(["/", "/", "./Applications/Tool.app"]) == "/Applications/Tool.app")
            #expect(InstallerPkgSystem.join(["/", "", "private/var/db"]) == "/private/var/db")
            #expect(InstallerPkgSystem.join(["/", "usr", "../etc/passwd"]) == nil)
            #expect(InstallerPkgSystem.join(["/", "/"]) == "/")
        }

        @Test func packageInfoGivesItsIdentifier() {
            let info = #"<?xml version="1.0" encoding="utf-8"?><pkg-info format-version="2" identifier="com.scriptingosx.Installomator" version="10.8" install-location="/" auth="root"><payload numberOfFiles="3"/></pkg-info>"#
            #expect(PackageInfo.identifier(in: Data(info.utf8)) == "com.scriptingosx.Installomator")
            #expect(PackageInfo.identifier(in: Data("<installer-gui-script/>".utf8)) == nil)
            #expect(PackageInfo.identifier(in: Data("not xml".utf8)) == nil)
        }

        @Test func deleteFileLeavesDirectoriesAndPruneLeavesFullOnes() throws {
            let directory = try TemporaryDirectory()
            let system = InstallerPkgSystem(markerDirectory: directory.url, receiptDirectories: [])
            let root = directory.url.path
            try FileManager.default.createDirectory(atPath: "\(root)/a/b", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: "\(root)/a/file", contents: Data())

            try system.deleteFile("\(root)/a/b")  // a directory: left
            #expect(FileManager.default.fileExists(atPath: "\(root)/a/b"))
            try system.removeDirectoryIfEmpty("\(root)/a")  // not empty: left
            #expect(FileManager.default.fileExists(atPath: "\(root)/a"))

            try system.deleteFile("\(root)/a/file")
            try system.deleteFile("\(root)/a/file")
            try system.removeDirectoryIfEmpty("\(root)/a/b")
            try system.removeDirectoryIfEmpty("\(root)/a")
            try system.removeDirectoryIfEmpty("\(root)/missing")
            #expect(!FileManager.default.fileExists(atPath: "\(root)/a"))
        }

        @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/productbuild")))
        func pkgutilReadsTheIdentifiersOfAComponentAndADistribution() async throws {
            let directory = try TemporaryDirectory()
            let root = directory.url.path
            try FileManager.default.createDirectory(atPath: "\(root)/payload/usr/local/astrolabe-test", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: "\(root)/payload/usr/local/astrolabe-test/file", contents: Data("hi".utf8))
            for id in ["com.example.astrolabe.a", "com.example.astrolabe.b"] {
                try await ProcessRunner.run("/usr/bin/pkgbuild", arguments: [
                    "--root", "\(root)/payload", "--identifier", id, "--version", "1", "--install-location", "/", "\(root)/\(id).pkg",
                ])
            }
            try await ProcessRunner.run("/usr/bin/productbuild", arguments: [
                "--package", "\(root)/com.example.astrolabe.a.pkg", "--package", "\(root)/com.example.astrolabe.b.pkg", "\(root)/dist.pkg",
            ])
            let system = InstallerPkgSystem(markerDirectory: directory.url, receiptDirectories: [])
            for (name, expected) in [("com.example.astrolabe.a", ["com.example.astrolabe.a"]), ("dist", ["com.example.astrolabe.a", "com.example.astrolabe.b"])] {
                let work = directory.url.appendingPathComponent("work-\(name)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let pkg = work.appendingPathComponent("package.pkg")
                try FileManager.default.copyItem(atPath: "\(root)/\(name).pkg", toPath: pkg.path)
                #expect(try await system.componentIdentifiers(of: pkg) == expected)
                await #expect(throws: PkgError.self) { try await system.checkSignature(pkg) }
            }
        }

        @Test func latestTagsRoundTripBesideTheMarkersAndAGarbledFileThrows() throws {
            let directory = try TemporaryDirectory()
            let system = InstallerPkgSystem(markerDirectory: directory.url.appendingPathComponent("pkg"), receiptDirectories: [])
            #expect(try system.latestTagCache().isEmpty)
            let cache = [toolLatest: LatestTagEntry(tag: "v1", checkedAt: Date(timeIntervalSince1970: 1_800_000_000))]
            try system.writeLatestTagCache(cache)
            #expect(try system.latestTagCache() == cache)
            #expect(try system.markers().isEmpty, "not a marker")
            try Data("garbage".utf8).write(to: system.latestTagsURL)
            #expect(throws: (any Error).self) { try system.latestTagCache() }
        }

        @Test func aWorkDirectoryIsPrivateAndRemoved() throws {
            let directory = try TemporaryDirectory()
            let system = InstallerPkgSystem(markerDirectory: directory.url, receiptDirectories: [], workRoot: directory.url.path)
            let work = try system.makeWorkDirectory()
            #expect(work.lastPathComponent.hasPrefix("astrolabe-pkg-"))
            let mode = try FileManager.default.attributesOfItem(atPath: work.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
            FileManager.default.createFile(atPath: work.appendingPathComponent("package.pkg").path, contents: Data())
            system.removeWorkDirectory(work)
            #expect(!FileManager.default.fileExists(atPath: work.path))
        }
    }

    // MARK: - Latest release

    struct LatestRelease {
        typealias Options = GitHubReleases.Options

        @Test func withNoOptionsItIsTheDefault() {
            #expect(Options().isDefault)
            #expect(!Options(prereleases: true).isDefault)
            #expect(!Options(tag: "^v2").isDefault)
            #expect(!Options(asset: .pkg).isDefault)
            #expect(!Options(order: .version).isDefault)
        }

        @Test func draftsAreNeverPicked() throws {
            let releases = [release(1, "v1"), release(2, "v2", draft: true)]
            #expect(try GitHubReleases.select(releases, Options(prereleases: true))?.tagName == "v1")
        }

        @Test func prereleasesOnlyWhenAsked() throws {
            let releases = [release(1, "v1"), release(2, "v2-rc1", prerelease: true)]
            #expect(try GitHubReleases.select(releases, Options(order: .published))?.tagName == "v1")
            #expect(try GitHubReleases.select(releases, Options(prereleases: true))?.tagName == "v2-rc1")
        }

        @Test func theTagPatternPinsALine() throws {
            let releases = [release(1, "v2.4"), release(2, "v3.0"), release(3, "v2.5")]
            #expect(try GitHubReleases.select(releases, Options(tag: #"^v2\."#))?.tagName == "v2.5")
            #expect(try GitHubReleases.select(releases, Options(tag: #"^v4\."#)) == nil)
        }

        @Test func anAssetCanBeRequired() throws {
            let releases = [release(1, "v1", assets: ["tool.pkg"]), release(2, "v2", assets: ["tool.zip"])]
            #expect(try GitHubReleases.select(releases, Options(asset: .pkg))?.tagName == "v1")
            #expect(try GitHubReleases.select(releases, Options(asset: .regex(#"\.zip$"#)))?.tagName == "v2")
            #expect(try GitHubReleases.select(releases, Options(asset: .filename("tool.dmg"))) == nil)
        }

        @Test func publishedOrderIsNewestFirst() throws {
            let releases = [
                release(1, "v3.0", published: "2026-01-01T00:00:00Z"),
                release(2, "v2.9", published: "2026-03-01T00:00:00Z"),
                release(3, "v2.10", published: "2026-02-01T00:00:00Z"),
            ]
            #expect(try GitHubReleases.select(releases, Options(asset: .pkg))?.tagName == "v2.9")
            #expect(try GitHubReleases.select(releases, Options(order: .version))?.tagName == "v3.0")
            #expect(try GitHubReleases.select(Array(releases.dropFirst()), Options(order: .version))?.tagName == "v2.10")
        }

        @Test func versionOrderSortsUnparseableTagsLast() throws {
            let releases = [release(1, "v1.0"), release(2, "nightly"), release(3, "v1.1-beta")]
            #expect(try GitHubReleases.select(releases, Options(order: .version))?.tagName == "v1.0")
            let none = [release(1, "alpha"), release(2, "beta")]
            #expect(try GitHubReleases.select(none, Options(order: .version))?.tagName == "beta", "newest published")
        }

        @Test func versionsStripALeadingV() {
            #expect(GitHubReleases.version(of: "v10.8") == BrewVersion("10.8"))
            #expect(GitHubReleases.version(of: "10.8") == BrewVersion("10.8"))
            #expect(GitHubReleases.version(of: "v1.2.3-beta") == nil)
        }

        @Test func noMatchThrows() throws {
            #expect(throws: GitHubReleasesError.noMatchingRelease(repo: "org/tool")) {
                try GitHubReleases.latestTag(of: "org/tool", in: [release(1, "v1", draft: true)], Options(order: .version))
            }
            #expect(try GitHubReleases.latestTag(of: "org/tool", in: [release(1, "v1")], Options(order: .version)) == "v1")
        }

        @Test func aBadPatternThrows() {
            #expect(throws: GitHubReleasesError.invalidPattern("(")) {
                try GitHubReleases.select([release(1, "v1")], Options(tag: "("))
            }
            #expect(throws: GitHubReleasesError.invalidPattern("[")) {
                try GitHubReleases.select([release(1, "v1")], Options(asset: .regex("[")))
            }
        }

        @Test func aTokenResolvesTrimmedOrThrows() throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("astrolabe-token-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: file) }
            try Data(" tok\n".utf8).write(to: file)
            #expect(try GitHubToken.file(file.path).resolve() == "tok")
            try Data("\n".utf8).write(to: file)
            #expect(throws: GitHubReleasesError.tokenUnavailable(.file(file.path))) { try GitHubToken.file(file.path).resolve() }
            #expect(throws: GitHubReleasesError.self) { try GitHubToken.environment("ASTROLABE_NO_SUCH_TOKEN_\(UUID().uuidString.prefix(8))").resolve() }
        }
    }
}
