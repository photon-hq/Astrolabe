extension EnvironmentValues {
    public var brew: BrewStates { BrewStates(environment: self) }
}

public struct BrewStates: Sendable {
    public enum Key: Hashable, Sendable {
        case formula(String)
        case cask(String)

        var id: ResourceID {
            switch self {
            case .formula(let name): BrewPackage.id(name, type: .formula)
            case .cask(let name): BrewPackage.id(name, type: .cask)
            }
        }
    }

    let environment: EnvironmentValues

    public subscript(_ key: Key) -> ResourceState<BrewStatus> {
        environment[BrewPackage.self, id: key.id]
    }
}

public struct BrewStatus: Equatable, Sendable {
    public let version: String?
    public var isInstalled: Bool { version != nil }
}

/// What Homebrew has installed. Each version is what `brew` runs: for a formula, the `opt`
/// link's target, otherwise (and for every cask) the highest version directory.
public struct BrewPackages: Equatable, Sendable {
    /// Short name → version.
    public var formulae: [String: String]
    /// Token → version.
    public var casks: [String: String]

    public init(formulae: [String: String] = [:], casks: [String: String] = [:]) {
        self.formulae = formulae
        self.casks = casks
    }

    /// The installed version of `name` (short or tap-qualified) as `type`, or `nil` when it
    /// isn't installed.
    public func version(of name: String, type: Brew.PackageType) -> String? {
        let short = BrewName.short(name)
        return switch type {
        case .formula: formulae[short]
        case .cask: casks[short]
        }
    }
}
