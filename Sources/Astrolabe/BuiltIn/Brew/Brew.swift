/// Keeps a Homebrew formula or cask installed, and at or above a minimum version.
///
/// ```swift
/// var body: some Component {
///     CommandLineTools()
///     Homebrew(owner: "ops")
///     Brew("wget")
///     Brew("firefox", type: .cask)
///     Brew("tailscale", version: .atLeast("1.102.0"))
/// }
/// ```
///
/// Waits until Homebrew is on the Mac. Declare `Homebrew(owner:)` so it gets installed and kept
/// owned by one account; without it, `Brew` runs as whoever owns an existing Homebrew. Every
/// `brew` runs as that owner, one at a time. A hand-run `brew uninstall` is undone within a
/// minute. Dropping it from `body` pauses management; use `Brew("wget").absent()` to uninstall.
/// Use canonical names (`python@3.13`, not the alias `python3`).
public struct Brew: Component {
    public enum PackageType: String, Sendable, Hashable, Codable {
        case formula
        case cask
    }

    /// Which installed versions satisfy this declaration. Not part of the id: changing it
    /// upgrades in place and never uninstalls.
    public enum Version: Sendable, Hashable {
        /// Any installed version. Never upgrades. The default.
        case installed
        /// `brew upgrade` while the installed version is below this. Homebrew installs its
        /// latest release, not this version itself.
        case atLeast(String)
    }

    let name: String
    let type: PackageType
    let version: Version

    public init(_ name: String, type: PackageType = .formula, version: Version = .installed) {
        self.name = name
        self.type = type
        self.version = version
    }

    private var package: BrewPackage {
        BrewPackage(name: name, type: type, minimum: version.minimum)
    }

    public var body: some Component { package }

    public func absent() -> AbsentResource { package.absent() }
}

extension Brew.Version {
    /// `.atLeast`'s floor, or `nil` for `.installed`.
    var minimum: String? {
        switch self {
        case .installed: nil
        case .atLeast(let minimum): minimum
        }
    }
}

/// Keeps one formula or cask installed and at `minimum` or above. Declared by `Brew`.
@Resource
struct BrewPackage: RemovableResource {
    static let kind = "astrolabe.brew"
    /// As declared, maybe tap-qualified (`cloudflare/cloudflare/cloudflared`). `brew install` gets it.
    let name: String
    let type: Brew.PackageType
    /// `.atLeast`'s floor, or `nil` for any installed version.
    let minimum: String?
    @Status var status: BrewStatus?

    static func id(_ name: String, type: Brew.PackageType) -> ResourceID {
        ResourceID("brew:\(type.rawValue):\(BrewName.short(name))")
    }

    var id: ResourceID { Self.id(name, type: type) }

    @concurrent func satisfied() async throws -> Satisfaction {
        try BrewName.validate(name)
        let packages = try await HomebrewReads.packages()
        let observation = BrewStatus(version: packages.version(of: name, type: type))
        await $status.publish(observation)
        let result = try observation.verdict(minimum: minimum)
        guard case .drifted = result else { return result }
        let owners = try await HomebrewReads.owners()
        guard BrewInstaller.owner(owners) != nil else { return .blocked(reason: BrewInstaller.blocker(owners)) }
        return result
    }

    @concurrent func rollout() async throws -> Satisfaction {
        let (observation, result) = try await BrewInstaller.ensure(name, type: type, minimum: minimum)
        await $status.publish(observation)
        return result
    }

    @concurrent func remove() async throws {
        try await BrewInstaller.uninstall(name, type: type)
    }

    /// Failures are mostly network, Homebrew missing or mid re-own (fixed within a minute), or
    /// a floor Homebrew doesn't offer yet.
    static var retryPolicy: RetryPolicy { .retry(Backoff(initial: .seconds(60), max: .seconds(3600))) }

    /// Mostly waiting for the lock: on first boot every package queues behind the others.
    /// Each `brew` command is capped by `ProcessRunner.Timeout.install` (1 h) on its own.
    static var timeout: Duration { .seconds(4 * 3600) }
}
