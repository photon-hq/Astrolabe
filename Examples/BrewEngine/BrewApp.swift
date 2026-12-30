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
    @Environment(\.ownerFile) var ownerFile
    @Environment(\.homebrew) var homebrew
    @Environment(\.packageFile) var packageFile

    var body: some Component {
        OwnerFile()
        PackageFile()
        CommandLineTools()
        if tools.isReady, ownerFile.isReady, let owner = ownerFile.status, !owner.isEmpty {
            Homebrew(owner: owner)
            if homebrew.isReady, packageFile.isReady, let packages = packageFile.status {
                for package in packages {
                    Brew(package.name, type: package.type, version: package.version)
                }
            }
        }
    }
}

extension EnvironmentValues {
    var ownerFile: ResourceState<String> { self[OwnerFile()] }
    var packageFile: ResourceState<[ListedPackage]> { self[PackageFile()] }
}

/// One line of `/etc/astrolabe-brew-packages`.
struct ListedPackage: Equatable, Sendable {
    let name: String
    let type: Brew.PackageType
    let version: Brew.Version
}

@Resource(.readOnly)
struct OwnerFile {
    static let kind = "example.ownerFile"
    let id = ResourceID("ownerFile")
    var checkInterval: Duration { .seconds(5) }

    func read() throws -> String {
        let text = try String(contentsOfFile: "/etc/astrolabe-homebrew-owner", encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }
}

/// `[cask] <name> [>= <version>]` per line. Blank lines and `#` comments are skipped.
@Resource(.readOnly)
struct PackageFile {
    static let kind = "example.packageFile"
    static let path = "/etc/astrolabe-brew-packages"
    let id = ResourceID("packageFile")
    var checkInterval: Duration { .seconds(5) }

    struct UnparseableLine: Error, CustomStringConvertible {
        let number: Int
        let line: String
        var description: String { "\(PackageFile.path):\(number): expected `[cask] <name> [>= <version>]`, got `\(line)`" }
    }

    func read() throws -> [ListedPackage] {
        let text = try String(contentsOfFile: Self.path, encoding: .utf8)
        var packages: [ListedPackage] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let content = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { continue }
            guard let package = Self.parse(content) else { throw UnparseableLine(number: index + 1, line: String(line)) }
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
