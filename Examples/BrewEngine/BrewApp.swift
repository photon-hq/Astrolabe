import Astrolabe
import Foundation

/// Exercises `Brew` on a farm Mac or a clean Apple-silicon VM.
///
/// Write the owner's short name (`whoami`) to `/etc/astrolabe-homebrew-owner`, and the packages
/// to `/etc/astrolabe-brew-packages`, one per line:
///
/// ```
/// wget
/// cask firefox
/// tailscale >= 1.102.0
/// ```
///
/// ```sh
/// echo ops | sudo tee /etc/astrolabe-homebrew-owner
/// printf 'wget\ncask firefox\n' | sudo tee /etc/astrolabe-brew-packages.new >/dev/null
/// sudo mv /etc/astrolabe-brew-packages.new /etc/astrolabe-brew-packages
/// sudo .build/release/BrewEngine --dry-run
/// sudo .build/release/BrewEngine             # installs the daemon
/// ```
///
@main
struct BrewApp: Astrolabe {
    @Environment(\.commandLineTools) var tools
    @Environment(\.homebrewOwner) var owner
    @Environment(\.homebrew) var homebrew
    @Environment(\.brewList) var packages

    var body: some Component {
        OwnerFile.self
        PackageFile.self
        CommandLineTools()
        if tools.isReady, owner.isReady, let name = owner.status, !name.isEmpty {
            Homebrew(owner: name)
            if homebrew.isReady, packages.isReady, let packages = packages.status {
                for package in packages {
                    Brew(package.name, type: package.type, version: package.version)
                }
            }
        }
    }
}

extension EnvironmentValues {
    var homebrewOwner: ResourceState<String> { self[OwnerFile.self] }
    var brewList: ResourceState<[ListedPackage]> { self[PackageFile.self] }
}

/// One line of `/etc/astrolabe-brew-packages`.
struct ListedPackage: Equatable, Sendable {
    let name: String
    let type: Brew.PackageType
    let version: Brew.Version
}

enum OwnerFile: Probe {
    static let checkInterval: Duration = .seconds(5)
    static let path = "/etc/astrolabe-homebrew-owner"

    static func read() throws -> String {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }
}

/// `[cask] <name> [>= <version>]` per line. Blank lines and `#` comments are skipped.
enum PackageFile: Probe {
    static let checkInterval: Duration = .seconds(5)
    static let path = "/etc/astrolabe-brew-packages"

    struct UnparseableLine: Error, CustomStringConvertible {
        let number: Int
        let line: String
        var description: String { "\(PackageFile.path):\(number): expected `[cask] <name> [>= <version>]`, got `\(line)`" }
    }

    static func read() throws -> [ListedPackage] {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        var packages: [ListedPackage] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let content = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { continue }
            guard let package = parse(content) else { throw UnparseableLine(number: index + 1, line: String(line)) }
            packages.append(package)
        }
        return packages
    }

    private static func parse(_ line: String) -> ListedPackage? {
        var words = line.split(whereSeparator: \.isWhitespace).map(String.init)
        var type = Brew.PackageType.formula
        if words.first == "cask" {
            type = .cask
            words.removeFirst()
        }
        switch words.count {
        case 1:
            return ListedPackage(name: words[0], type: type, version: .installed)
        case 3 where words[1] == ">=":
            return ListedPackage(name: words[0], type: type, version: .atLeast(words[2]))
        default:
            return nil
        }
    }
}
