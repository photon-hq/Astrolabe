import Foundation
import Semaphore

/// The Mac `Pkg` acts on, plus the lock its rollouts and removals share.
///
/// Task-local so the engine's operations inherit the same system and lock.
final class PkgContext: Sendable {
    @TaskLocal static var current = PkgContext(system: InstallerPkgSystem())

    let system: any PkgSystem
    /// One `installer` or uninstall at a time: two `installer`s at once can fail on macOS's
    /// install lock, and an uninstall must not read another package's receipts half written.
    let lock = AsyncSemaphore(value: 1)
    let latest: PkgLatestTags

    init(system: any PkgSystem) {
        self.system = system
        latest = PkgLatestTags(system: system)
    }
}

/// Installs, upgrades and uninstalls `.pkg`s, and keeps what it installed in a marker.
enum PkgInstaller {
    static func install(_ target: PkgTarget, token: GitHubToken?) async throws {
        let context = PkgContext.current
        let system = context.system
        try await locked(context) {
            let old = try await PkgInspection.read(target, fresh: true)
            guard case .drifted = old.verdict else { return false }
            let claimed = try otherClaims(excluding: target.key, system)
            guard claimed.isDisjoint(with: old.owned.keys) else { throw PkgError.unsafeOwnership }
            if let marker = old.marker, old.installedTarget == target, let dropped = marker.installation?.upgradeCleanup,
               Set(marker.receipts).subtracting(dropped).isSubset(of: old.owned.keys) {
                try await finishCleanup(
                    target, stamps: old.owned, dropped: dropped, installedAt: marker.installedAt,
                    filesRemoved: marker.installation?.phase == .forgetting(receipts: dropped), system
                )
                return true
            }

            try Task.checkCancellation()
            let directory = try system.makeWorkDirectory()
            defer { system.removeWorkDirectory(directory) }
            let pkg = try await target.fetch(into: directory, token: token, system)
            try Task.checkCancellation()
            if !target.allowUntrusted { try await system.checkSignature(pkg) }
            try Task.checkCancellation()
            let inferred = try await system.componentIdentifiers(of: pkg)
            try Task.checkCancellation()
            let before = try system.receiptStamps()
            guard inferred.allSatisfy(PkgMarker.validReceiptID), claimed.isDisjoint(with: inferred),
                  old.owned.allSatisfy({ before[$0.key] == $0.value }) else { throw PkgError.unsafeOwnership }
            let owned = Array(old.owned.keys)
            let date = system.now()
            try system.writeMarker(PkgMarker(target, phase: .installing, stamps: old.owned, installedAt: date))
            do {
                try Task.checkCancellation()
                try await system.install(pkg, allowUntrusted: target.allowUntrusted)
                try Task.checkCancellation()
            } catch {
                let after = try system.receiptStamps()
                let captured = receipts(inferred: inferred, owned: owned, before: before, after: after)
                let known = captured.union(owned).subtracting(claimed)
                let stamps = after.filter { known.contains($0.key) }
                try system.writeMarker(PkgMarker(target, phase: .interrupted, stamps: stamps, installedAt: date))
                throw error
            }
            let after = try system.receiptStamps()
            let installed = receipts(inferred: inferred, owned: owned, before: before, after: after)
            let repairing = old.installedTarget == target && (old.marker?.installation?.phase ?? .complete) == .complete
            let required = repairing ? Set(old.marker?.receipts ?? []).subtracting(owned) : []
            guard !installed.isDisjoint(with: written(before: before, after: after)), required.isSubset(of: installed),
                  installed.allSatisfy(PkgMarker.validReceiptID), claimed.isDisjoint(with: installed) else {
                try system.writeMarker(PkgMarker(target, phase: .unverified, stamps: old.owned, installedAt: date))
                return true
            }
            let dropped = Set(owned).subtracting(installed).sorted()
            let stamps = old.owned.merging(after.filter { installed.contains($0.key) }) { _, new in new }
            if dropped.isEmpty {
                try system.writeMarker(PkgMarker(target, phase: .complete, stamps: stamps, installedAt: date))
            } else {
                try system.writeMarker(PkgMarker(target, phase: .cleaning(dropped: dropped), stamps: stamps, installedAt: date))
                try await finishCleanup(target, stamps: stamps, dropped: dropped, installedAt: date, system)
            }
            return true
        }
    }

    private static func finishCleanup(
        _ target: PkgTarget, stamps: [String: Date], dropped: [String], installedAt: Date,
        filesRemoved: Bool = false, _ system: any PkgSystem
    ) async throws {
        let removed = Set(dropped)
        if !filesRemoved {
            try await removeFiles(stamps.filter { removed.contains($0.key) }, system)
            try system.writeMarker(PkgMarker(target, phase: .forgetting(receipts: dropped), stamps: stamps, installedAt: installedAt))
        }
        try await forget(dropped, stamps: stamps, system)
        let kept = stamps.filter { !removed.contains($0.key) }
        try Task.checkCancellation()
        try system.writeMarker(PkgMarker(target, phase: .complete, stamps: kept, installedAt: installedAt))
    }

    static func uninstall(_ pkg: PkgInstall) async throws {
        let context = PkgContext.current
        let system = context.system
        let key = pkg.source.key
        try await locked(context) {
            guard let marker = try system.marker(key) else { return false }
            try marker.validate(key: key)
            let target: PkgTarget
            if let installation = marker.installation {
                target = installation.target
            } else {
                target = try await pkg.resolvedTarget(cachedOnly: true)
            }
            let inspection = PkgInspection(target: target, marker: marker, stamps: try system.receiptStamps())
            guard inspection.installedTarget != nil, !inspection.ownershipChanged,
                  !marker.receipts.isEmpty, try otherClaims(excluding: key, system).isDisjoint(with: marker.receipts)
            else { throw PkgError.unsafeOwnership }
            var remaining = inspection.owned
            let missing = Set(marker.receipts).subtracting(remaining.keys)
            switch marker.installation?.phase ?? .complete {
            case .installing, .unverified:
                throw PkgError.unsafeOwnership
            case .complete, .interrupted, .cleaning, .removing:
                guard missing.isEmpty else { throw PkgError.unsafeOwnership }
            case .forgetting(let ids):
                guard missing.isSubset(of: ids) else { throw PkgError.unsafeOwnership }
                try await forget(ids, stamps: remaining, system)
                for id in ids { remaining[id] = nil }
            }
            if !remaining.isEmpty {
                let ids = remaining.keys.sorted()
                try await removeFiles(remaining, system) {
                    try system.writeMarker(PkgMarker(target, phase: .removing, stamps: remaining, installedAt: marker.installedAt))
                }
                try system.writeMarker(PkgMarker(target, phase: .forgetting(receipts: ids), stamps: remaining, installedAt: marker.installedAt))
                try await forget(ids, stamps: remaining, system)
            }
            try Task.checkCancellation()
            try system.deleteMarker(key)
            guard try system.marker(key) == nil else { throw PkgError.removalIncomplete }
            return true
        }
    }

    private static func otherClaims(excluding key: String, _ system: any PkgSystem) throws -> Set<String> {
        Set(try system.markers().filter { $0.key != key }.flatMap(\.receipts))
    }

    /// Pure: the receipts of `inferred` this package owns now. Those `installer` just wrote, and
    /// those an earlier version installed (`owned`) that are still on the Mac. An optional choice
    /// it skipped is dropped, even when something else installed that receipt. When none of
    /// `inferred`, every receipt `installer` wrote.
    static func receipts(inferred: [String], owned: [String], before: [String: Date], after: [String: Date]) -> Set<String> {
        let written = written(before: before, after: after)
        return Set(inferred).intersection(written.union(Set(owned).intersection(after.keys)))
    }

    /// Pure: the receipts that are new since `before`, or whose database file changed.
    static func written(before: [String: Date], after: [String: Date]) -> Set<String> {
        Set(after.compactMap { id, stamp in before[id] == stamp ? nil : id })
    }

    /// Call under the lock. Removes what the receipts list and no other receipt claims:
    /// launchd jobs booted out, then files deleted, then directories pruned deepest first, only
    /// when empty and never `protectedDirectories`.
    private static func removeFiles(
        _ expected: [String: Date], _ system: any PkgSystem, beforeDeletion: () throws -> Void = {}
    ) async throws {
        let targets = expected.keys.sorted()
        let stamps = try system.receiptStamps()
        guard expected.allSatisfy({ stamps[$0.key] == $0.value }) else { throw PkgError.unsafeOwnership }

        var files: Set<String> = []
        var directories: Set<String> = []
        for id in targets {
            try Task.checkCancellation()
            let paths = try await system.receiptPaths(id)
            files.formUnion(paths.files)
            directories.formUnion(paths.directories)
        }
        guard files.union(directories).allSatisfy({ !$0.contains("\0") && InstallerPkgSystem.join([$0]) == $0 }),
              !files.contains(where: isProtected) else { throw PkgError.unsafeOwnership }
        var claimed: Set<String> = []
        for other in Set(stamps.keys).subtracting(targets).sorted() {
            try Task.checkCancellation()
            let paths = try await system.receiptPaths(other)
            claimed.formUnion(paths.files.map { $0.lowercased() })
            claimed.formUnion(paths.directories.map { $0.lowercased() })
        }
        files = files.filter { !claimed.contains($0.lowercased()) }
        directories = directories.filter { !claimed.contains($0.lowercased()) }
        guard try system.receiptStamps() == stamps else { throw PkgError.unsafeOwnership }
        try Task.checkCancellation()
        try beforeDeletion()

        for file in files.sorted() {
            try Task.checkCancellation()
            if let agent = launchdJob(file) { await system.bootout(plist: file, agent: agent) }
        }
        for file in files.sorted() {
            try Task.checkCancellation()
            try system.deleteFile(file)
        }
        let prunable = directories.filter { !isProtected($0) }.sorted { lhs, rhs in
            let (l, r) = (depth(lhs), depth(rhs))
            return l != r ? l > r : lhs < rhs
        }
        for directory in prunable {
            try Task.checkCancellation()
            try system.removeDirectoryIfEmpty(directory)
        }
    }

    private static func forget(_ ids: [String], stamps: [String: Date], _ system: any PkgSystem) async throws {
        let current = try system.receiptStamps()
        for id in ids where current[id] != nil {
            guard current[id] == stamps[id] else { throw PkgError.unsafeOwnership }
            try Task.checkCancellation()
            try await system.forget(id)
        }
        guard try system.receipts().isDisjoint(with: ids) else { throw PkgError.removalIncomplete }
    }

    /// Never pruned, even when a receipt lists them and they're empty.
    private static let protectedDirectories = Set([
        "/", "/Applications", "/Applications/Utilities", "/Library", "/Library/Application Support",
        "/Library/Caches", "/Library/Extensions", "/Library/Frameworks", "/Library/LaunchAgents",
        "/Library/LaunchDaemons", "/Library/Logs", "/Library/Preferences", "/Library/PrivilegedHelperTools",
        "/Library/Security", "/Library/StartupItems", "/System", "/Users", "/bin", "/sbin", "/etc", "/var",
        "/tmp", "/opt", "/opt/homebrew", "/private", "/private/etc", "/private/var", "/private/tmp", "/usr",
        "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/share", "/usr/local", "/usr/local/bin",
        "/usr/local/sbin", "/usr/local/lib", "/usr/local/include", "/usr/local/share", "/usr/local/etc",
        "/usr/local/opt", "/usr/local/share/man",
    ].map { $0.lowercased() })

    /// Protected, or right under `/`.
    static func isProtected(_ directory: String) -> Bool {
        protectedDirectories.contains(directory.lowercased()) || depth(directory) <= 1
    }

    /// For a launchd plist: `false` for a daemon, `true` for an agent. `nil` for anything else.
    static func launchdJob(_ path: String) -> Bool? {
        guard path.hasSuffix(".plist") else { return nil }
        if path.hasPrefix("/Library/LaunchDaemons/") { return false }
        if path.hasPrefix("/Library/LaunchAgents/") { return true }
        return nil
    }

    // MARK: - Private

    private static func depth(_ path: String) -> Int {
        path.split(separator: "/").count
    }

    /// Runs `body` holding the context's lock. Waiting is cancellable.
    private static func locked(_ context: PkgContext, _ body: () async throws -> Bool) async throws {
        guard !ResourceContext.isDryRun else { throw PkgError.dryRun }
        try await context.lock.waitUnlessCancelled()
        defer { context.lock.signal() }
        try Task.checkCancellation()
        do {
            let changed = try await body()
            guard changed else { return }
        } catch {
            await ResourceContext.cache?.invalidate(PkgInspection.cacheKey)
            throw error
        }
        await ResourceContext.cache?.invalidate(PkgInspection.cacheKey)
    }
}

enum PkgError: ResourceFailure, Equatable, Sendable, CustomStringConvertible {
    /// The release has no asset matching the filter.
    case noMatchingAsset(repo: String, tag: String)
    /// The download answered with something other than 200.
    case downloadFailed(url: String, status: Int)
    /// The URL source's download doesn't match its declared `sha256`.
    case checksumMismatch(name: String, expected: String, actual: String)
    /// `pkgutil --check-signature` failed, and `allowUntrusted` isn't set.
    case untrusted(output: String)
    /// `installer` exited non-zero.
    case installFailed(output: String)
    /// `pkgutil --pkg-info-plist` printed no plist.
    case unreadableReceipt(String)
    case unresolvedTag(repo: String)
    case invalidMarker
    case unsafeOwnership
    case removalIncomplete
    case credentialedURL
    case dryRun

    var failureMessage: String {
        switch self {
        case .unresolvedTag: "Latest package tag could not be verified"
        case .checksumMismatch: "Package checksum mismatch"
        case .noMatchingAsset: "No matching package asset"
        case .unreadableReceipt: "Package receipt could not be read"
        default: description
        }
    }

    var description: String {
        switch self {
        case .noMatchingAsset(let repo, let tag):
            "\(repo) \(tag) has no matching asset"
        case .downloadFailed(_, let status):
            "package download failed (status \(status))"
        case .checksumMismatch(let name, let expected, let actual):
            "\(name)'s download has sha256 \(actual), not \(expected)"
        case .untrusted:
            "the package isn't signed by a trusted identity"
        case .installFailed:
            "installer failed"
        case .unreadableReceipt(let id):
            "pkgutil printed no info for receipt \(id)"
        case .unresolvedTag(let repo):
            "\(repo): the latest release isn't known yet"
        case .invalidMarker:
            "invalid package installation marker"
        case .unsafeOwnership:
            "package receipt ownership could not be verified"
        case .removalIncomplete:
            "package removal could not be verified"
        case .credentialedURL:
            "package URLs must not contain credentials, query strings or fragments"
        case .dryRun:
            "package changes are disabled during a dry run"
        }
    }
}
