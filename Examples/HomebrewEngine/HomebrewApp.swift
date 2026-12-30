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
    @Environment(\.ownerFile) var ownerFile

    var body: some Component {
        OwnerFile()
        CommandLineTools()
        if tools.isReady, ownerFile.isReady, let owner = ownerFile.status, !owner.isEmpty {
            Homebrew(owner: owner)
        }
    }
}

extension EnvironmentValues {
    var ownerFile: ResourceState<String> { self[OwnerFile()] }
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
