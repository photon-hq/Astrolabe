extension EnvironmentValues {
    public var homebrew: ResourceState<HomebrewStatus> {
        self[HomebrewInstall.self, id: HomebrewInstall.serviceID]
    }
}

public struct HomebrewStatus: Equatable, Sendable {
    public let owners: [String]
    public let runsAsOwner: Bool?
    public let pathsAreSet: Bool
    public var isInstalled: Bool { !owners.isEmpty }

    func verdict(owner: String) -> Satisfaction {
        guard isInstalled else { return .drifted(reason: "Homebrew is missing") }
        guard owners == [owner] else { return .drifted(reason: "Homebrew ownership differs") }
        guard pathsAreSet else { return .drifted(reason: "Homebrew PATH configuration differs") }
        guard let runsAsOwner else { return .blocked(reason: "Homebrew execution unverified in dry run") }
        return runsAsOwner ? .satisfied : .drifted(reason: "Homebrew cannot run as its owner")
    }
}

enum HomebrewReads {
    private static let packageKey = "astrolabe.brew.packages"
    private static let ownerKey = "astrolabe.homebrew.owners"

    static func packages() async throws -> BrewPackages {
        let system = HomebrewContext.current.system
        guard let cache = ResourceContext.cache else { return try system.packages() }
        return try await cache.read(packageKey, for: .seconds(30)) { try system.packages() }
    }

    static func owners() async throws -> [String] {
        let context = HomebrewContext.current
        let read: @Sendable () async throws -> [String] = {
            try await HomebrewInstaller.locked(context) { try context.system.owners() }
        }
        guard let cache = ResourceContext.cache else { return try await read() }
        return try await cache.read(ownerKey, for: .seconds(30), load: read)
    }

    static func changingInventory(_ change: () async throws -> Void) async throws {
        try Task.checkCancellation()
        do {
            try await change()
        } catch {
            await invalidate()
            throw error
        }
        await invalidate()
    }

    private static func invalidate() async {
        guard let cache = ResourceContext.cache else { return }
        await cache.invalidate(packageKey)
        await cache.invalidate(ownerKey)
    }
}
