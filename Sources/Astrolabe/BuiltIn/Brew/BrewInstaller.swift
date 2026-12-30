enum BrewName {
    static func short(_ name: String) -> String {
        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        return components.count == 3 ? String(components[2]) : name
    }

    static func validate(_ name: String) throws {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 3 else { throw BrewError.invalidName }
        for part in parts {
            guard let first = part.first, first.isLetter || first.isNumber,
                  part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".+-_@".contains($0)) })
            else { throw BrewError.invalidName }
        }
    }
}

extension Brew.PackageType {
    var flag: String { "--\(rawValue)" }
}

extension BrewStatus {
    func verdict(minimum: String?) throws -> Satisfaction {
        if let minimum {
            guard let floor = BrewVersion(minimum) else { throw BrewError.uncomparableVersion }
            if let version {
                guard let current = BrewVersion(version) else { throw BrewError.uncomparableVersion }
                if current < floor { return .drifted(reason: "Installed version is below the minimum") }
            }
        }
        return isInstalled ? .satisfied : .drifted(reason: "Package is missing")
    }
}

enum BrewInstaller {
    static func ensure(
        _ name: String, type: Brew.PackageType, minimum: String?
    ) async throws -> (BrewStatus, Satisfaction) {
        try BrewName.validate(name)
        let context = HomebrewContext.current
        let system = context.system
        let short = BrewName.short(name)
        return try await HomebrewInstaller.locked(context) {
            let current = BrewStatus(version: try system.packageVersion(short, type: type))
            guard try current.verdict(minimum: minimum) != .satisfied else { return (current, .satisfied) }
            let owners = try system.owners()
            guard let owner = owner(owners) else { return (current, .blocked(reason: blocker(owners))) }
            let verb = current.isInstalled ? "upgrade" : "install"
            try await HomebrewReads.changingInventory {
                try await system.brew([verb, type.flag, name], as: owner)
            }
            let observed = BrewStatus(version: try system.packageVersion(short, type: type))
            return (observed, try observed.verdict(minimum: minimum))
        }
    }

    static func uninstall(_ name: String, type: Brew.PackageType) async throws {
        try BrewName.validate(name)
        let context = HomebrewContext.current
        let system = context.system
        let short = BrewName.short(name)
        try await HomebrewInstaller.locked(context) {
            guard try system.packageVersion(short, type: type) != nil else { return }
            let owners = try system.owners()
            guard let owner = owner(owners) else { throw BrewError.homebrewUnavailable(blocker(owners)) }
            try await HomebrewReads.changingInventory {
                try await system.brew(["uninstall", type.flag, short], as: owner)
            }
            guard try system.packageVersion(short, type: type) == nil else { throw BrewError.didNotUninstall }
        }
    }

    static func owner(_ owners: [String]) -> String? {
        guard owners.count == 1, let owner = owners.first,
              let uid = HomebrewContext.current.system.uid(of: owner), uid != 0 else { return nil }
        return owner
    }

    static func blocker(_ owners: [String]) -> String {
        owners.isEmpty ? "Homebrew is missing" : "Homebrew needs one non-root owner"
    }
}

enum BrewError: ResourceFailure, Equatable, Sendable, CustomStringConvertible {
    case invalidName
    case homebrewUnavailable(String)
    case didNotUninstall
    case uncomparableVersion
    case commandFailed

    var description: String {
        switch self {
        case .invalidName: "Expected a Homebrew package name or user/tap/name"
        case .homebrewUnavailable(let reason): reason
        case .didNotUninstall: "Package is still installed after brew uninstall"
        case .uncomparableVersion: "Cannot compare the installed or minimum Homebrew version"
        case .commandFailed: "Homebrew package command failed"
        }
    }
}
