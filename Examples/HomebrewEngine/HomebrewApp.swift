import Astrolabe
import Foundation

/// Exercises `Homebrew` on a farm Mac or a clean Apple-silicon VM, ideally at the login window.
///
/// Write the owner's short name (`whoami`) to `/etc/astrolabe-homebrew-owner`, then run it:
///
/// ```sh
/// echo ops | sudo tee /etc/astrolabe-homebrew-owner
/// sudo .build/release/HomebrewEngine --dry-run
/// sudo .build/release/HomebrewEngine             # installs the daemon
/// ```
///
/// Write another account to the file and the prefix is re-owned, with nothing downloaded. Empty
/// the file and Homebrew is no longer declared, which leaves it in place.
///
/// The owner comes from a file, not an environment variable: the daemon launchd starts never
/// sees the environment of the `sudo` that installed it.
@main
struct HomebrewApp: Astrolabe {
    @Environment(\.commandLineTools) var tools
    @Environment(\.homebrewOwner) var owner

    var body: some Component {
        OwnerFile.self
        CommandLineTools()
        if tools.isReady, owner.isReady, let name = owner.status, !name.isEmpty {
            Homebrew(owner: name)
        }
    }
}

extension EnvironmentValues {
    var homebrewOwner: ResourceState<String> { self[OwnerFile.self] }
}

enum OwnerFile: Probe {
    static let checkInterval: Duration = .seconds(5)
    static let path = "/etc/astrolabe-homebrew-owner"

    static func read() throws -> String {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }
}
