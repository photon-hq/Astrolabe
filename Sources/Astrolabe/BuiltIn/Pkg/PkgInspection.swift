import Foundation

struct PkgTarget: Codable, Equatable, Sendable {
    enum Source: Codable, Equatable, Sendable {
        case gitHub(repo: String, tag: String, asset: GitHubAsset.Filter)
        case url(url: URL, name: String, sha256: String?)
    }

    let source: Source
    let allowUntrusted: Bool

    var key: String {
        switch source {
        case .gitHub(let repo, _, _): repo
        case .url(_, let name, _): name
        }
    }

    var tag: String? {
        if case .gitHub(_, let tag, _) = source { tag } else { nil }
    }

    func matchesLegacyHash(_ hash: String) -> Bool {
        switch source {
        case .gitHub(let repo, let tag, let asset):
            hash == Hash.of(PkgInstall.kind, "gitHub", repo, tag, asset.hashDescription, allowUntrusted)
        case .url(let url, let name, let sha256):
            hash == Hash.of(PkgInstall.kind, "url", name, url.absoluteString, sha256, allowUntrusted)
        }
    }
}

struct PkgMarker: Codable, Equatable, Sendable {
    enum Phase: Codable, Equatable, Sendable {
        case installing
        case interrupted
        case cleaning(dropped: [String])
        case complete
        case unverified
        case removing
        case forgetting(receipts: [String])
    }

    struct Installation: Codable, Equatable, Sendable {
        let target: PkgTarget
        let phase: Phase
        let stamps: [String: TimeInterval]

        var upgradeCleanup: [String]? {
            switch phase {
            case .cleaning(let dropped): dropped
            case .forgetting(let ids) where ids.count < stamps.count: ids
            default: nil
            }
        }
    }

    let key: String
    let receipts: [String]
    let installedAt: Date
    let installation: Installation?
    private let legacyHash: String?
    var hash: String { legacyHash ?? "" }

    private enum CodingKeys: String, CodingKey {
        case key, receipts, installedAt, installation
        case legacyHash = "hash"
    }

    init(key: String, hash: String, receipts: [String], installedAt: Date) {
        self.key = key
        self.legacyHash = hash
        self.receipts = receipts
        self.installedAt = installedAt
        installation = nil
    }

    init(_ target: PkgTarget, phase: Phase, stamps: [String: Date], installedAt: Date) {
        key = target.key
        receipts = stamps.keys.sorted()
        self.installedAt = installedAt
        installation = Installation(target: target, phase: phase, stamps: stamps.mapValues(\.timeIntervalSince1970))
        legacyHash = nil
    }

    func validate(key expected: String) throws {
        let ids = Set(receipts)
        guard key == expected, !key.isEmpty, ids.count == receipts.count,
              ids.allSatisfy(Self.validReceiptID) else { throw PkgError.invalidMarker }
        if let installation {
            guard legacyHash == nil, installation.target.key == key,
                  ids == Set(installation.stamps.keys) else { throw PkgError.invalidMarker }
            switch installation.phase {
            case .cleaning(let dropped), .forgetting(let dropped):
                let pending = Set(dropped)
                guard !pending.isEmpty, pending.count == dropped.count, pending.isSubset(of: ids) else {
                    throw PkgError.invalidMarker
                }
                if case .cleaning = installation.phase, pending == ids { throw PkgError.invalidMarker }
            default:
                break
            }
        } else if legacyHash == nil {
            throw PkgError.invalidMarker
        }
    }

    static func validReceiptID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("-") && !id.contains("/") && !id.contains(where: \.isNewline) && !id.contains("\0")
    }
}

struct PkgInspection {
    static let cacheKey = "astrolabe.pkg.receipts"
    let target: PkgTarget
    let marker: PkgMarker?
    let owned: [String: Date]
    let ownershipChanged: Bool

    static func read(_ target: PkgTarget, fresh: Bool) async throws -> Self {
        let system = PkgContext.current.system
        let marker = try system.marker(target.key)
        try marker?.validate(key: target.key)
        let stamps: [String: Date]
        if !fresh, let cache = ResourceContext.cache {
            stamps = try await cache.read(cacheKey, for: .seconds(60)) { try system.receiptStamps() }
        } else {
            stamps = try system.receiptStamps()
        }
        return Self(target: target, marker: marker, stamps: stamps)
    }

    init(target: PkgTarget, marker: PkgMarker?, stamps: [String: Date]) {
        self.target = target
        self.marker = marker
        var owned: [String: Date] = [:]
        var changed = false
        if let marker {
            for id in marker.receipts {
                guard let stamp = stamps[id] else { continue }
                if let recorded = marker.installation?.stamps[id] {
                    changed = changed || recorded != stamp.timeIntervalSince1970
                } else {
                    changed = changed || stamp.timeIntervalSince(marker.installedAt) >= 1
                }
                owned[id] = stamp
            }
        }
        self.owned = owned
        ownershipChanged = changed
    }

    var installedTarget: PkgTarget? {
        guard let marker else { return nil }
        if let installation = marker.installation { return installation.target }
        return target.matchesLegacyHash(marker.hash) ? target : nil
    }

    var status: PkgStatus {
        let complete = (marker?.installation?.phase ?? .complete) == .complete
        let installed = complete && installedTarget != nil && !ownershipChanged &&
            !owned.isEmpty && owned.count == marker?.receipts.count
        return PkgStatus(isInstalled: installed, installedTag: installed ? installedTarget?.tag : nil, receipts: owned.keys.sorted())
    }

    var verdict: Satisfaction {
        guard let marker else { return .drifted(reason: "Package has no installation marker") }
        guard let installedTarget else {
            return .blocked(reason: "Unverified legacy package marker; inspect the installation")
        }
        guard !ownershipChanged else { return .blocked(reason: "Package receipt changed outside Astrolabe") }
        switch marker.installation?.phase ?? .complete {
        case .installing, .interrupted, .removing, .forgetting:
            return .drifted(reason: "Package operation was interrupted")
        case .cleaning(let dropped):
            guard Set(dropped).isSubset(of: owned.keys) else {
                return .blocked(reason: "A receipt disappeared before package cleanup was verified")
            }
            return .drifted(reason: "Package upgrade cleanup is unfinished")
        case .unverified:
            return .blocked(reason: "Unverified installation; installer wrote no verifiable receipt")
        case .complete:
            guard !marker.receipts.isEmpty else { return .blocked(reason: "Unverified installation without receipts") }
            guard installedTarget == target else { return .drifted(reason: "Installed package target differs") }
            guard owned.count == marker.receipts.count else { return .drifted(reason: "Package receipt is missing") }
            return .satisfied
        }
    }
}

actor PkgLatestTags {
    private let system: any PkgSystem
    private var saved: [LatestTagQuery: LatestTagEntry]?
    private var failures: [LatestTagQuery: Date] = [:]

    init(system: any PkgSystem) {
        self.system = system
    }

    func resolve(_ query: LatestTagQuery, cachedOnly: Bool) async throws -> String {
        if saved == nil { saved = try system.latestTagCache() }
        let cached = saved?[query]
        let now = system.now()
        if let cached, (0..<3600).contains(now.timeIntervalSince(cached.checkedAt)) { return cached.tag }
        if cachedOnly || failures[query].map({ (0..<300).contains(now.timeIntervalSince($0)) }) == true {
            guard let cached else { throw PkgError.unresolvedTag(repo: query.repo) }
            return cached.tag
        }
        let tag: String
        do {
            tag = try await system.latestTag(query)
            guard !tag.isEmpty else { throw PkgError.unresolvedTag(repo: query.repo) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if !ResourceContext.isDryRun { failures[query] = system.now() }
            guard let cached else { throw PkgError.unresolvedTag(repo: query.repo) }
            return cached.tag
        }
        try Task.checkCancellation()
        if !ResourceContext.isDryRun {
            var updated = saved ?? [:]
            updated[query] = LatestTagEntry(tag: tag, checkedAt: system.now())
            try system.writeLatestTagCache(updated)
            saved = updated
            failures[query] = nil
        }
        return tag
    }
}
