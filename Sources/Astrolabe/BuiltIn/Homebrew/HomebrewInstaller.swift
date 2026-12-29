import Semaphore

final class HomebrewContext: Sendable {
    @TaskLocal static var current = HomebrewContext(system: InstallScriptHomebrew())

    let system: any HomebrewSystem
    let lock = AsyncSemaphore(value: 1)

    init(system: any HomebrewSystem) {
        self.system = system
    }
}

enum HomebrewInstaller {
    static let missingTools = Satisfaction.blocked(reason: "Working Command Line Tools are required to repair Homebrew")

    static func inspect(owner: String) async throws -> HomebrewStatus {
        let context = HomebrewContext.current
        try validate(owner, context.system)
        return try await locked(context) { try await read(owner, context.system) }
    }

    static func ensure(owner: String) async throws -> (HomebrewStatus, Satisfaction) {
        let context = HomebrewContext.current
        let system = context.system
        try validate(owner, system)
        let toolsReady = try await CommandLineToolsReads.usable()
        return try await locked(context) {
            let current = try await read(owner, system)
            let result = current.verdict(owner: owner)
            guard case .drifted = result else { return (current, result) }
            guard toolsReady else { return (current, missingTools) }
            try await HomebrewReads.changingInventory {
                if !current.isInstalled {
                    try system.createPrefix()
                    try Task.checkCancellation()
                    try await system.reown(owner)
                    try Task.checkCancellation()
                    try await system.runInstallScript(as: owner)
                } else if current.owners != [owner] || current.runsAsOwner == false {
                    try await system.reown(owner)
                }
                try Task.checkCancellation()
                if try !system.pathsAreSet() { try system.addToPaths() }
            }
            let observed = try await read(owner, system)
            return (observed, observed.verdict(owner: owner))
        }
    }

    private static func validate(_ owner: String, _ system: any HomebrewSystem) throws {
        guard system.isAppleSilicon() else { throw HomebrewError.unsupportedArchitecture }
        guard let uid = system.uid(of: owner) else { throw HomebrewError.unknownOwner(owner) }
        guard uid != 0 else { throw HomebrewError.ownerIsRoot(owner) }
    }

    private static func read(_ owner: String, _ system: any HomebrewSystem) async throws -> HomebrewStatus {
        let owners = try system.owners()
        let pathsAreSet = try system.pathsAreSet()
        var runsAsOwner: Bool?
        if owners == [owner], !ResourceContext.isDryRun {
            runsAsOwner = try await system.brewVersion(as: owner) != nil
        }
        return HomebrewStatus(owners: owners, runsAsOwner: runsAsOwner, pathsAreSet: pathsAreSet)
    }

    static func locked<T>(_ context: HomebrewContext, _ body: () async throws -> T) async throws -> T {
        try await context.lock.waitUnlessCancelled()
        defer { context.lock.signal() }
        try Task.checkCancellation()
        return try await body()
    }
}

enum HomebrewError: ResourceFailure, Equatable, Sendable, CustomStringConvertible {
    case unsupportedArchitecture
    case unknownOwner(String)
    case ownerIsRoot(String)
    case installScriptUnavailable(status: Int)
    case installScriptFailed

    var failureMessage: String {
        switch self {
        case .unknownOwner: "Unknown Homebrew owner"
        case .ownerIsRoot: "Homebrew requires a non-root owner"
        default: description
        }
    }

    var description: String {
        switch self {
        case .unsupportedArchitecture:
            "Homebrew installs only on Apple silicon"
        case .unknownOwner(let owner):
            "no user named \(owner) on this Mac to own Homebrew"
        case .ownerIsRoot(let owner):
            "Homebrew refuses root as its owner (\(owner) is uid 0)"
        case .installScriptUnavailable(let status):
            "fetching Homebrew's install.sh returned HTTP \(status) or an empty script"
        case .installScriptFailed:
            "Homebrew's install.sh failed"
        }
    }
}
