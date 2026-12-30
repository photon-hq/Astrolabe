extension EnvironmentValues {
    public var commandLineTools: ResourceState<CommandLineToolsStatus> {
        self[CommandLineToolsInstall.self, id: CommandLineToolsInstall.serviceID]
    }

    var commandLineToolsCatalog: ResourceState<CLTCatalog> {
        self[CommandLineToolsCatalog.self, id: CommandLineToolsCatalog.serviceID]
    }
}

public struct CommandLineToolsStatus: Equatable, Sendable {
    public let installed: CLTVersion?
    public let developerPathIsValid: Bool
    public var isInstalled: Bool { installed != nil }

    func verdict(minimum: CLTVersion?) -> Satisfaction {
        guard let installed else { return .drifted(reason: "Command Line Tools are missing") }
        if let minimum, installed < minimum { return .drifted(reason: "Command Line Tools are below the minimum") }
        guard developerPathIsValid else { return .drifted(reason: "Invalid developer path") }
        return .satisfied
    }
}

enum CommandLineToolsReads {
    static func inspect() async throws -> CommandLineToolsStatus {
        let context = CommandLineToolsContext.current
        return try await CLTInstaller.locked(context) { try await read(context.system) }
    }

    static func usable() async throws -> Bool {
        try await inspect().verdict(minimum: nil) == .satisfied
    }

    static func read(_ system: any CommandLineToolsSystem) async throws -> CommandLineToolsStatus {
        let installed = try await system.installedVersion()
        let developerPathIsValid = try await system.selectionIsValid()
        return CommandLineToolsStatus(installed: installed, developerPathIsValid: developerPathIsValid)
    }
}

struct CLTCatalog: Equatable, Sendable {
    let latestAvailable: CLTVersion?
}

@Resource
struct CommandLineToolsCatalog {
    static let kind = "astrolabe.commandLineTools.catalog"
    static let serviceID = ResourceID("commandLineTools:catalog")
    var id: ResourceID { Self.serviceID }
    var checkInterval: Duration { .seconds(6 * 3600) }
    static var retryPolicy: RetryPolicy { CommandLineToolsInstall.retryPolicy }
    static var timeout: Duration { CommandLineToolsInstall.timeout }
    @Status var status: CLTCatalog?

    private struct Expired: Error {}

    @concurrent func satisfied() async throws -> Satisfaction {
        guard !ResourceContext.isDryRun else { return .blocked(reason: "Command Line Tools catalog unverified in dry run") }
        if let cache = ResourceContext.cache {
            do {
                let catalog: CLTCatalog = try await cache.read(Self.kind, for: checkInterval) { throw Expired() }
                await $status.publish(catalog)
                return .satisfied
            } catch is Expired {}
        }
        return .drifted(reason: "Command Line Tools catalog refresh due")
    }

    @concurrent func rollout() async throws -> Satisfaction {
        let catalog = try await CLTInstaller.refreshCatalog()
        try Task.checkCancellation()
        if let cache = ResourceContext.cache {
            await cache.invalidate(Self.kind)
            _ = try await cache.read(Self.kind, for: checkInterval) { catalog }
        }
        await $status.publish(catalog)
        return .satisfied
    }
}
