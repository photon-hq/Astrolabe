import Semaphore

final class CommandLineToolsContext: Sendable {
    @TaskLocal static var current = CommandLineToolsContext(system: SoftwareUpdateCLT())

    let system: any CommandLineToolsSystem
    let lock = AsyncSemaphore(value: 1)

    init(system: any CommandLineToolsSystem) {
        self.system = system
    }
}

enum CLTInstaller {
    static func refreshCatalog() async throws -> CLTCatalog {
        let context = CommandLineToolsContext.current
        return try await locked(context) {
            let installed = try await context.system.installedVersion()
            let products = try await withTrigger(context) { try await context.system.list() }
            let latest = [installed, products.map(\.version).max()].compactMap { $0 }.max()
            return CLTCatalog(latestAvailable: latest)
        }
    }

    static func ensure(minimum: CLTVersion?) async throws -> CommandLineToolsStatus {
        let context = CommandLineToolsContext.current
        let system = context.system
        return try await locked(context) {
            var observed = try await CommandLineToolsReads.read(system)
            if !satisfies(observed.installed, minimum) {
                try Task.checkCancellation()
                try await system.forgetStaleReceipts()
                let picked = try await withTrigger(context) {
                    let offered = try await system.list()
                    guard let product = offered
                        .filter({ product in minimum.map { product.version >= $0 } ?? true })
                        .max(by: { $0.version < $1.version })
                    else { throw CLTError.notOffered(minimum: minimum, offered: offered.map(\.version)) }
                    try Task.checkCancellation()
                    try await system.install(product)
                    return product
                }
                observed = try await CommandLineToolsReads.read(system)
                guard satisfies(observed.installed, minimum ?? picked.version) else {
                    throw CLTError.didNotTake(expected: minimum ?? picked.version, installed: observed.installed)
                }
            }
            if !observed.developerPathIsValid {
                try Task.checkCancellation()
                try await system.ensureSelected()
                observed = try await CommandLineToolsReads.read(system)
            }
            return observed
        }
    }

    static func remove() async throws {
        let context = CommandLineToolsContext.current
        let system = context.system
        try await locked(context) {
            var state = try await system.removalState()
            if case .standalone(let expected) = state {
                try Task.checkCancellation()
                try system.removeStandalone(expected)
                state = try await system.removalState()
            }
            guard state != .absent else { return }
            guard state == .staleReceipts else { throw CLTError.didNotRemove }
            try Task.checkCancellation()
            try await system.forgetStaleReceipts()
            guard try await system.removalState() == .absent else { throw CLTError.didNotRemove }
        }
    }

    static func locked<T>(_ context: CommandLineToolsContext, _ body: () async throws -> T) async throws -> T {
        try await context.lock.waitUnlessCancelled()
        defer { context.lock.signal() }
        try Task.checkCancellation()
        return try await body()
    }

    private static func withTrigger<T>(_ context: CommandLineToolsContext, _ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        try context.system.placeTrigger()
        let result: T
        do {
            result = try await body()
        } catch {
            try context.system.removeTrigger()
            throw error
        }
        try context.system.removeTrigger()
        return result
    }

    private static func satisfies(_ installed: CLTVersion?, _ minimum: CLTVersion?) -> Bool {
        guard let installed else { return false }
        return minimum.map { installed >= $0 } ?? true
    }
}

enum CLTError: ResourceFailure, Sendable, CustomStringConvertible {
    case notOffered(minimum: CLTVersion?, offered: [CLTVersion])
    case didNotTake(expected: CLTVersion, installed: CLTVersion?)
    case unreadableReceipt
    case unsafeRemoval
    case didNotRemove

    var description: String {
        switch self {
        case .notOffered(let minimum, let offered):
            "softwareupdate offers no Command Line Tools\(minimum.map { " at \($0) or newer" } ?? "")"
                + (offered.isEmpty ? "" : " (offered: \(offered.map(\.description).joined(separator: ", ")))")
        case .didNotTake(let expected, let installed):
            "softwareupdate installed Command Line Tools, but the Mac shows \(installed?.description ?? "none"), not \(expected) or newer"
        case .unreadableReceipt:
            "Cannot read the Command Line Tools receipt"
        case .unsafeRemoval:
            "Cannot safely identify the standalone Command Line Tools package"
        case .didNotRemove:
            "Standalone Command Line Tools files or receipts remain"
        }
    }
}
