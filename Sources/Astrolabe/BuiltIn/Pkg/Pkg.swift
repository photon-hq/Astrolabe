import CryptoKit
import Foundation

/// Keeps a `.pkg` installed, from a GitHub release or a URL.
///
/// ```swift
/// var body: some Component {
///     Pkg(.gitHub("org/tool", tag: "v1.4.0"))
///     Pkg(.gitHub("org/other", tag: .latest))
///     Pkg(.gitHub("org/private", tag: .named(tag), asset: .regex(#"arm64\.pkg$"#), token: .file("/etc/astrolabe/github-token")))
///     Pkg(.url(URL(string: "https://example.com/x-2.1.pkg")!, name: "x", sha256: "…"))
/// }
/// ```
///
/// Read `@Environment(\.pkg)` by repository or URL source name. A new tag or URL upgrades
/// in place. A `.latest` check refreshes the concrete tag hourly, retaining the last known
/// tag across restarts and GitHub outages.
///
/// Packages must be signed unless `allowUntrusted` is set. Only the token reference is
/// persisted. The installer records the selected source, trust policy and receipts under
/// `/Library/Application Support/Astrolabe/pkg/`. An unverifiable install is not ready.
///
/// Omitting a package pauses management. Use `.absent()` to remove its managed receipts
/// and the files they own exclusively. Uninstall scripts and per-user leftovers are not run
/// or found.
public struct Pkg: Component {
    private let installation: PkgInstall

    public init(_ source: PkgSource, allowUntrusted: Bool = false) {
        installation = PkgInstall(source: source, allowUntrusted: allowUntrusted)
    }

    public var body: some Component { installation }

    public func absent() -> AbsentResource { installation.absent() }
}

extension EnvironmentValues {
    public var pkg: PkgStates { PkgStates(values: self) }
}

public struct PkgStates: Sendable {
    let values: EnvironmentValues

    public subscript(_ key: String) -> ResourceState<PkgStatus> {
        values[PkgInstall.self, id: PkgInstall.id(for: key)]
    }
}

public struct PkgStatus: Equatable, Sendable {
    public let isInstalled: Bool
    public let installedTag: String?
    public let receipts: [String]
}

/// Where a `.pkg` comes from.
public enum PkgSource: Codable, Sendable, Hashable {
    /// The release of `repo` (`org/tool`) tagged `tag`, or its newest with `.latest`, and its
    /// first asset matching `asset`. A `token` reads private repos.
    case gitHub(_ repo: String, tag: GitHubTag, asset: GitHubAsset.Filter = .pkg, token: GitHubToken? = nil)
    /// The `.pkg` at a public, credential-free URL. `name` keys it across URL changes.
    /// With `sha256`, a download that doesn't match is never installed.
    case url(_ url: URL, name: String, sha256: String? = nil)

    enum GitHubCodingKeys: String, CodingKey { case _0 = "repo", tag, asset, token }
    enum UrlCodingKeys: String, CodingKey { case _0 = "url", name, sha256 }

    /// What stays the same from one version to the next: the repo, or the URL source's `name`.
    public var key: String {
        switch self {
        case .gitHub(let repo, _, _, _): repo
        case .url(_, let name, _): name
        }
    }
}

/// Keeps one `.pkg` installed at the declared version. Declared by `Pkg`.
@Resource
struct PkgInstall: RemovableResource, Equatable {
    static let kind = "astrolabe.pkg"
    let source: PkgSource
    let allowUntrusted: Bool
    @Status var status: PkgStatus?

    init(source: PkgSource, allowUntrusted: Bool) {
        if case .url(let url, let name, let sha256) = source {
            self.source = .url(url, name: name, sha256: sha256?.lowercased())
        } else {
            self.source = source
        }
        self.allowUntrusted = allowUntrusted
    }

    static func id(for key: String) -> ResourceID { ResourceID("pkg:\(key)") }
    var id: ResourceID { Self.id(for: source.key) }

    static func == (lhs: PkgInstall, rhs: PkgInstall) -> Bool {
        lhs.allowUntrusted == rhs.allowUntrusted && lhs.source.withoutToken == rhs.source.withoutToken
    }

    func satisfied() async throws -> Satisfaction {
        let target = try await resolvedTarget()
        return try await inspect(target)
    }

    func rollout() async throws -> Satisfaction {
        let target = try await resolvedTarget()
        try await PkgInstaller.install(target, token: source.token)
        return try await inspect(target, fresh: true)
    }

    func remove() async throws {
        try await PkgInstaller.uninstall(self)
    }

    private func inspect(_ target: PkgTarget, fresh: Bool = false) async throws -> Satisfaction {
        let inspection = try await PkgInspection.read(target, fresh: fresh)
        await $status.publish(inspection.status)
        return inspection.verdict
    }

    func resolvedTarget(cachedOnly: Bool = false) async throws -> PkgTarget {
        guard !source.key.isEmpty else { throw PkgError.invalidMarker }
        let resolved: PkgTarget.Source
        switch source {
        case .gitHub(let repo, let tag, let asset, let token):
            let concrete: String
            switch tag.kind {
            case .named(let name):
                concrete = name
            case .latest(var options):
                options.asset = options.asset ?? asset
                let query = LatestTagQuery(repo: repo, token: token, options: options)
                concrete = try await PkgContext.current.latest.resolve(query, cachedOnly: cachedOnly)
            }
            resolved = .gitHub(repo: repo, tag: concrete, asset: asset)
        case .url(let url, let name, let sha256):
            try source.validateURL()
            resolved = .url(url: url, name: name, sha256: sha256?.lowercased())
        }
        return PkgTarget(source: resolved, allowUntrusted: allowUntrusted)
    }

    /// Failures are mostly network, a release without its asset yet, or a signature.
    static var retryPolicy: RetryPolicy { .retry(Backoff(initial: .seconds(60), max: .seconds(3600))) }

    /// Waiting out other packages for the lock, the download, and `installer`.
    static var timeout: Duration { .seconds(2 * 3600) }
}

extension PkgSource {
    var withoutToken: Self {
        guard case .gitHub(let repo, let tag, let asset, _) = self else { return self }
        return .gitHub(repo, tag: tag, asset: asset)
    }

    var token: GitHubToken? {
        if case .gitHub(_, _, _, let token) = self { token } else { nil }
    }

    func validateURL() throws {
        guard case .url(let url, _, _) = self else { return }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw PkgError.credentialedURL
        }
    }

    public func encode(to encoder: any Encoder) throws {
        try validateURL()
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .gitHub(let repo, let tag, let asset, let token):
            var fields = container.nestedContainer(keyedBy: GitHubCodingKeys.self, forKey: .gitHub)
            try fields.encode(repo, forKey: ._0)
            try fields.encode(tag, forKey: .tag)
            try fields.encode(asset, forKey: .asset)
            try fields.encodeIfPresent(token, forKey: .token)
        case .url(let url, let name, let sha256):
            var fields = container.nestedContainer(keyedBy: UrlCodingKeys.self, forKey: .url)
            try fields.encode(url, forKey: ._0)
            try fields.encode(name, forKey: .name)
            try fields.encodeIfPresent(sha256, forKey: .sha256)
        }
    }
}

extension PkgTarget {
    func fetch(into directory: URL, token: GitHubToken?, _ system: any PkgSystem) async throws -> URL {
        let destination = directory.appendingPathComponent("package.pkg")
        switch source {
        case .gitHub(let repo, let tag, let filter):
            let token = try token?.resolve()
            let release = try await system.release(repo, tag: tag, token: token)
            guard release.tagName == tag, let asset = GitHubReleases.selectAsset(in: release, filter: filter) else {
                throw PkgError.noMatchingAsset(repo: repo, tag: tag)
            }
            try await system.download(GitHubReleases.makeAssetDownloadRequest(asset: asset, token: token), to: destination)
        case .url(let url, let name, let sha256):
            try await system.download(URLRequest(url: url), to: destination)
            if let sha256 {
                let actual = try PkgSource.sha256(of: destination)
                guard actual == sha256.lowercased() else {
                    throw PkgError.checksumMismatch(name: name, expected: sha256.lowercased(), actual: actual)
                }
            }
        }
        return destination
    }
}

extension PkgSource {
    /// The lowercase hex SHA-256 of the file, read in chunks.
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
