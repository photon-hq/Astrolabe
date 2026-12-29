/// Keeps the Xcode Command Line Tools installed, headlessly, through `softwareupdate`.
///
/// ```swift
/// var body: some Component {
///     CommandLineTools()                      // install if missing
///     CommandLineTools(version: .latest)      // …and keep it at the newest Apple offers
/// }
/// ```
///
/// Installs the newest CLT Apple offers this macOS, and installs it again if someone deletes it:
/// `installed` is read every minute. Never downgrades. Dropping it from `body` leaves CLT in
/// place. Use `.absent()` to remove the standalone package, never an Xcode selection.
public struct CommandLineTools: Component {
    public enum Version: Sendable, Equatable {
        /// Any installed version. Installs the newest if missing, never updates. The default.
        case installed
        /// Also updates when Apple ships a newer CLT for this macOS (checked every 6 hours) or
        /// after a macOS upgrade.
        case latest
    }

    let version: Version
    @Environment(\.commandLineToolsCatalog) private var catalog

    public init(version: Version = .installed) {
        self.version = version
    }

    public var body: some Component {
        switch version {
        case .installed:
            CommandLineToolsInstall(minimum: nil)
        case .latest:
            CommandLineToolsCatalog()
            CommandLineToolsInstall(
                minimum: catalog.status?.latestAvailable,
                waitingForCatalog: catalog.isReady && catalog.status != nil ? nil : true
            )
        }
    }

    public func absent() -> AbsentResource {
        CommandLineToolsInstall(minimum: nil).absent()
    }
}

/// Keeps the Xcode Command Line Tools at `minimum` or newer. Declared by `CommandLineTools`.
@Resource
struct CommandLineToolsInstall: RemovableResource {
    static let kind = "astrolabe.commandLineTools"
    let minimum: CLTVersion?
    var waitingForCatalog: Bool? = nil
    @Status var status: CommandLineToolsStatus?

    /// One per Mac.
    static let serviceID = ResourceID("commandLineTools")
    var id: ResourceID { Self.serviceID }

    @concurrent func satisfied() async throws -> Satisfaction {
        let observed = try await CommandLineToolsReads.inspect()
        await $status.publish(observed)
        guard waitingForCatalog != true else { return .blocked(reason: "Latest Command Line Tools version unverified") }
        return observed.verdict(minimum: minimum)
    }

    @concurrent func rollout() async throws -> Satisfaction {
        guard waitingForCatalog != true else { return try await satisfied() }
        let observed = try await CLTInstaller.ensure(minimum: minimum)
        await $status.publish(observed)
        return observed.verdict(minimum: minimum)
    }

    @concurrent func remove() async throws {
        try await CLTInstaller.remove()
    }

    /// Failures are mostly network (catalog unreachable), and each attempt lists the catalog.
    static var retryPolicy: RetryPolicy { .retry(Backoff(initial: .seconds(120), max: .seconds(3600))) }

    /// Waiting out another holder of the lock (e.g. a catalog check), plus a listing and an
    /// install of its own.
    static var timeout: Duration { .seconds(3 * 3600) }
}
