import Astrolabe

/// Exercises the v2 engine on a staging host.
///
/// `sudo` edit `/tmp/astrolabe-staging/state.json` — a map of file name to contents — and the
/// engine makes `/tmp/astrolabe-staging/<name>` match it:
///
/// ```sh
/// sudo mkdir -p /tmp/astrolabe-staging
/// echo '{"a.txt": "1"}' | sudo tee /tmp/astrolabe-staging/state.json
/// sudo .build/release/StagingEngine             # installs the daemon
/// sudo .build/release/StagingEngine --dry-run   # reports drift without writing
/// ```
///
/// Each rollout waits 10 seconds before writing, a window to change state mid-rollout.
/// Contents starting with `FAIL` make the rollout throw, to exercise `.rollback`.
@main
struct StagingApp: Astrolabe {
    @Environment(\.stagingFiles) var files

    var body: some Component {
        StateFile.self
        if files.isReady, let values = files.status {
            for (name, contents) in values.sorted(by: { $0.key < $1.key }) {
                StagingFile(path: "\(StateFile.directory)/\(name)", contents: contents)
            }
        }
    }
}
