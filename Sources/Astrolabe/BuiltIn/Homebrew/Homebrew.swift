/// Keeps Homebrew installed at `/opt/homebrew` and owned by `owner`, headlessly, with Homebrew's
/// own `install.sh`.
///
/// ```swift
/// var body: some Component {
///     CommandLineTools()
///     Homebrew(owner: "ops")
/// }
/// ```
///
/// `owner` is one account's short name (what `whoami` prints), never root. Every `brew` runs as
/// it. Run `brew` by hand as the owner too: `brew as-brew-user install wget`. Files anyone else
/// creates in the prefix are given back to `owner` within a minute.
///
/// Repairs wait for working Command Line Tools. Existing installations can be verified without
/// declaring `CommandLineTools()` in `body`.
///
/// A deleted Homebrew is installed again. Changing `owner` re-owns the prefix. Keeping Homebrew
/// current is `brew update`'s job. Never uninstalls: dropping it from `body` leaves Homebrew and
/// every formula in place. Apple silicon only, as Homebrew is on macOS.
public struct Homebrew: Component {
    let owner: String

    public init(owner: String) {
        self.owner = owner
    }

    public var body: some Component {
        HomebrewInstall(owner: owner)
    }
}

/// Keeps Homebrew installed and owned by `owner` alone. Declared by `Homebrew`.
@Resource
struct HomebrewInstall {
    static let kind = "astrolabe.homebrew"
    /// Owns the prefix. Every later `brew` runs as this user.
    let owner: String
    @Status var status: HomebrewStatus?

    /// One per Mac.
    static let serviceID = ResourceID("homebrew")
    var id: ResourceID { Self.serviceID }

    @concurrent func satisfied() async throws -> Satisfaction {
        let observed = try await HomebrewInstaller.inspect(owner: owner)
        await $status.publish(observed)
        let result = observed.verdict(owner: owner)
        guard case .drifted = result else { return result }
        guard try await CommandLineToolsReads.usable() else { return HomebrewInstaller.missingTools }
        return result
    }

    @concurrent func rollout() async throws -> Satisfaction {
        let (observed, result) = try await HomebrewInstaller.ensure(owner: owner)
        await $status.publish(observed)
        return result
    }

    /// Failures are mostly network, a missing CLT, or a missing owner, and each install fetches
    /// Homebrew from GitHub.
    static var retryPolicy: RetryPolicy { .retry(Backoff(initial: .seconds(60), max: .seconds(3600))) }

    /// Waiting out another holder of the lock, plus a re-own, `install.sh`, and the checks.
    static var timeout: Duration { .seconds(3 * 3600) }
}
