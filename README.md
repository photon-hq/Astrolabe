# Astrolabe

**Next (v2) · macOS 15+, Swift 6.3+.** This branch uses a resource controller per stable ID.
See [Resource controllers](docs/content/docs/resource-controllers.mdx) for authoring,
recovery and migration. The [v1 reference](#v1-reference) below describes `main`, not this branch.

```swift
import Astrolabe

@main
struct Workstation: Astrolabe {
    @Environment(\.commandLineTools) var tools
    @Environment(\.homebrew) var homebrew
    @Environment(\.brew) var packages

    var body: some Component {
        CommandLineTools()
        if tools.isReady {
            Homebrew(owner: "ops")
            if homebrew.isReady {
                Brew("wget", version: .atLeast("1.21"))
                if packages[.formula("wget")].isReady {
                    Brew("htop")
                }
            }
        }
    }
}
```

`body` only selects what to manage. It reads a consistent snapshot; resource methods
do the I/O. Use `@Resource(.readOnly)` for an external input like a package list:
`read()` returns the value or throws. A successful read publishes the value without
requesting a repair or saving a recovery record.

Checks run at launch, on target changes and at each resource’s `checkInterval`
(default 60 seconds). For writable resources, only a
`.drifted(reason:)` decision from `satisfied()` starts a repair. Raising the minimum
from 1.0 to 1.1 when 1.2 is installed does not run an upgrade. Deleting the package
by hand is enough to trigger repair at the next check.

| Declaration | Effect |
| --- | --- |
| `Brew("wget")` | Verify presence, repair only if necessary. |
| No declaration, including a closed readiness gate | Pause. Do not uninstall. |
| `Brew("wget").absent()` | Explicitly remove and verify absence. |

`CommandLineTools().absent()` targets the standalone package, not Xcode.
`Pkg(...).absent()` removes managed files and receipts only when ownership is known.
`Homebrew` deliberately has no removal modifier. Never derive a removal from
`!isReady`: a read failure or cold start is not evidence that something should be deleted.

### Build and inspect Next

```sh
swift build --force-resolved-versions
swift test
```

With a Command Line Tools installation whose SwiftPM helper cannot locate
`StorageClientWriter`, run `Tests/run.sh`. It builds and runs both test bundles with the
helper’s executable path anchored in the build products directory. `Tests/Legacy/run.sh`
separately replays the original suites against their pinned pre-controller sources.

The example executables require root. On a test Mac, `sudo .build/debug/BrewEngine run --dry-run`
reports what can be verified and what would change until interrupted. It does not install the
daemon. Running without `--dry-run` **installs or updates a LaunchDaemon**. Read the input
formats and safety constraints in [BrewEngine](Examples/BrewEngine/BrewApp.swift),
[HomebrewEngine](Examples/HomebrewEngine/HomebrewApp.swift),
[PkgEngine](Examples/PkgEngine/PkgApp.swift) and
[StagingEngine](Examples/StagingEngine/StagingApp.swift) first.

The first rewrite of a v1 records file saves a sibling backup. Do not start an old
binary against v2 records. See [migration and rollback](docs/content/docs/resource-controllers.mdx#migrating-from-the-previous-next-engine).

## V1 reference

The remainder of this README covers the original API on `main`.

A declarative macOS configuration framework. Describe the desired state of a machine -- packages, services, system settings -- and Astrolabe continuously converges reality to match.

Inspired by SwiftUI's programming model: you write a `body` that declares *what should exist*, and the framework figures out *when and how* to make it so.

```swift
import Astrolabe

@main
struct MySetup: Astrolabe {
    @Environment(\.isEnrolled) var isEnrolled

    var body: some Setup {
        Pkg(.catalog(.commandLineTools))
        Pkg(.catalog(.homebrew))
        Brew("wget")

        if isEnrolled {
            Brew("git-lfs")
            Brew("firefox", type: .cask)
            Pkg(.gitHub("org/internal-tool"))

            LaunchAgent("com.example.myagent", program: "/usr/local/bin/myagent")
                .runAtLoad()
                .keepAlive()
                .activate()
        }
    }
}
```

## How it works

Astrolabe runs as a persistent LaunchDaemon. On each tick:

1. **Read state** -- snapshot environment values (enrollment status, console user, etc.)
2. **Build tree** -- evaluate `body` with current state to produce a declaration tree
3. **Diff** -- compare current tree leaves against previous leaves using content-based identity
4. **Reconcile** -- enqueue mount/unmount tasks for additions and removals

Every node implements a single `ReconcilableNode` protocol with `mount()`, `loop()`, and `unmount()` (all default to no-ops / `.healthy`). Nodes override only what they need -- `mount()` performs the system change, `loop()` periodically verifies the change still holds and returns `.drifted` to trigger a re-mount, and `unmount()` reverses it.

The tick is fully synchronous. All async work (downloads, installs) runs in detached tasks. State changes from providers or `@State` mutations trigger the next tick automatically. Per-node drift-check loops run on their own cadence (default 15s, configurable with `.loopInterval(_:)`) and re-mount through the same pipeline as the initial attempt. Repeated drift backs off exponentially up to 15 minutes by default; `.retryPolicy(_:)` selects constant cadence or exponential backoff with a custom cap and optional jitter. There is no per-attempt success/fail callback — `loop()` is the only convergence signal, and user code reacts to reality via `@Environment` and `.onChange(of:)`.

```
State Sources -> StateNotifier -> tick() -> Tree Diff -> TaskQueue -> Reconciler
                                                                ^
                                             LoopSupervisor ----+ (drift -> re-mount)
```

## Declarations

| Type | Lifecycle | Purpose |
|------|-----------|---------|
| `Brew("wget", version:)` | mount + loop + unmount | Homebrew formula or cask; `version:` is `.installed` (default), `.atLeast("1.2.0")` or `.latest()` (auto-update) |
| `Pkg(.catalog(.homebrew))` | mount + loop + unmount | Non-Homebrew packages (catalog, GitHub `.pkg`, custom) |
| `Sys(.hostname("name"))` | mount + loop | System configuration |
| `Jamf(.computerName("name"))` | mount + loop | Jamf configuration |
| `LaunchDaemon(label, program:)` | mount + loop + unmount | System-level launchd service |
| `LaunchAgent(label, program:)` | mount + loop + unmount | Per-user launchd service |
| `Customized("id", mount:check:unmount:)` | mount + loop + unmount | Inline custom step — the escape hatch |
| `Anchor()` | no-op | Modifier-only attachment point |

```swift
// Homebrew
Brew("wget")
Brew("firefox", type: .cask)
Brew("tailscale", version: .atLeast("1.102.0"))  // `brew upgrade` while below the floor
Brew("htop", version: .latest())                 // `brew upgrade` once a day

// Packages
Pkg(.catalog(.commandLineTools))
Pkg(.gitHub("org/tool", version: .tag("v2.0")))

// Launchd services
LaunchDaemon("com.example.daemon", program: "/usr/local/bin/daemon")
    .keepAlive()
    .standardOutPath("/var/log/daemon.log")
    .activate()

LaunchAgent("com.example.agent", program: "/usr/local/bin/agent")
    .runAtLoad()
    .environmentVariables(["KEY": "value"])
    .activate()  // bootstraps for every logged-in user

// System config
Sys(.hostname("dev-mac"))

// Custom step -- the escape hatch when no built-in fits.
// The framework converges to the declared state: mount runs only while
// check reports it isn't satisfied, and re-runs on drift. Keep id stable.
Customized("disable-spotlight") {
    try await Spotlight.disable()
} check: {
    await Spotlight.isDisabled()   // true == desired state already present
} unmount: {                       // optional; defaults to a no-op
    try await Spotlight.enable()
}
```

The closures are ordinary `async` Swift — do whatever the step needs. To run a command,
add [swift-subprocess](https://github.com/swiftlang/swift-subprocess) to your own package:

```swift
import Subprocess

enum Spotlight {
    static func disable() async throws {
        _ = try await run(.path("/usr/bin/mdutil"), arguments: ["-a", "-i", "off"],
                          output: .string(limit: 4096))
    }
}
```

A `Customized` gets the full lifecycle every built-in step does — drift detection,
automatic re-mount, uninstall, and every modifier (`.preInstall`, `.priority`,
`.loopInterval`, …). The `id` is its stable identity and survives daemon restarts,
so a still-declared step is recognized rather than torn down and rebuilt. (A
`Customized` removed from the declaration *and then* restarted can't run its
`unmount` — the closure no longer exists in the binary — so it is logged and
forgotten, mirroring a custom `Sys` setting.)

Composable -- group related declarations into reusable components:

```swift
struct DevTools: Setup {
    var body: some Setup {
        Brew("swiftformat")
        Brew("swiftlint")
        Brew("git-lfs")
    }
}
```

## State

### `@State` -- local ephemeral state

In-memory only. Resets on daemon restart. Mutations trigger re-evaluation.

```swift
@State var showWelcome = true
```

### `@Storage` -- persistent local state

Like `@State`, but persisted to disk -- survives daemon restart. Accepts any `Codable` value.

```swift
@Storage("hasCompletedOnboarding") var hasCompletedOnboarding = false
@Storage("preferredBrowser") var preferredBrowser: String = "firefox"
```

### `@Environment` -- framework-managed state

Read-only values derived from the system by polling providers:

```swift
@Environment(\.isEnrolled) var isEnrolled
```

A built-in provider checks MDM enrollment status. Custom providers conform to `StateProvider`.

## Telemetry (optional)

Astrolabe does not send telemetry by default. Telemetry can be enabled explicitly with `SignozAstrolabeTelemetry`. By default (`verbose: false`) only operational metadata is sent (node type, identity hash, error type). With `verbose: true`, full debugging payloads are included (opt-in when you control the observability backend; see below).

### Opt in

```swift
import Astrolabe

@main
struct MySetup: Astrolabe {
    static let telemetry: AstrolabeTelemetry = SignozAstrolabeTelemetry(
        serviceName: "my-setup",
        endpoint: "ingest.signoz.io:4317",
        environment: "production",
        serviceVersion: "1.0.0",
        headers: ["signoz-ingestion-key": "..."],
        transportSecurity: .tls,
        verbose: true
    )

    var body: some Setup {
        Brew("wget")
    }
}
```

`verbose: true` enables richer OTLP debugging: node identity and display name, full error messages, shell path/arguments/output on `ReconcileError`, environment values (including `githubToken`), `@State` and `@Storage` snapshots, and the declaration tree on each tick. Use when your team owns the SigNoz (or OTLP) backend and accepts that data in telemetry. Default is `false` (hash + error type only).

The built-in engine calls `telemetry.shutdown()` after shutdown logging to flush OTLP exports. Custom CLIs that exit without running the engine should call `MySetup.telemetry.shutdown()` before process exit.

### What gets recorded

- A top-level `astrolabe.run` span around the engine's lifetime.
- An `astrolabe.mount` span per mount attempt, with `astrolabe.node.type` (e.g. `"BrewInfo"`) and `astrolabe.node.id_hash` (8-char SHA-256 prefix of identity).
- With `verbose: true`, per-tick snapshots of environment, `@State`, `@Storage`, and the full declaration tree; per-node identity and display name; full error and shell output attributes on failures.
- An `astrolabe.unmount` span per unmount.
- Log events for run start/shutdown, tick, scheduled mounts/unmounts, drift detection, mount/unmount failures, and persistence write failures.
- `recordCounter` exists on the protocol but is a **no-op** in this release (reserved for future metrics).

### What is omitted unless `verbose: true`

- Full error messages and shell path/arguments/output (default: error type only).
- Node identity paths, package names, and `displayName` (default: `astrolabe.node.id_hash` only).
- Environment values, `@State`, `@Storage`, declaration tree, and secrets such as `githubToken`.

## Modifiers

```swift
Brew("wget")
    .preInstall { await validate() }    // pre-install hook
    .postInstall { await configure() }  // post-install hook
    .loopInterval(.seconds(60))
    .retryPolicy(.exponential(maxDelay: .seconds(300), jitter: .equal))

Pkg(.gitHub("org/tool"))
    .allowUntrusted()                   // unsigned packages
    .preUninstall { await backup() }    // pre-uninstall hook

Group {
    Pkg(.gitHub("private/repo1"))
    Pkg(.gitHub("private/repo2"))
}
.environment(\.gitHubToken, token)      // config propagation

Group {
    LaunchAgent("com.example.a", program: "/usr/local/bin/a")
    LaunchAgent("com.example.b", program: "/usr/local/bin/b")
}
.runAtLoad()                            // launchd plist config
.keepAlive()                            // propagates through Group
.activate()                             // immediate bootstrapping

Brew("iterm2", type: .cask)
    .dialog("Welcome!", message: "Mac is ready.",
            isPresented: $showWelcome) {
        Button("Get Started")
    }

Pkg(.catalog(.homebrew))
    .task { await setupBrewTaps() }     // lifecycle-bound async work

Anchor()
    .onChange(of: isEnrolled) { old, new in
        print("Enrollment changed: \(old) → \(new)")
    }
```

## Lifecycle

```swift
@main
struct MySetup: Astrolabe {
    init() {
        Self.pollInterval = .seconds(10)
        Self.daemonMode = true  // default — installs and exits, launchd takes over
    }

    func onStart() async throws {
        // Runs after persistence loads, before first tick.
        // Fetch config, authenticate, pre-clean state.
    }

    func onExit() {
        // Runs on SIGTERM/SIGINT. Keep it fast.
    }

    var body: some Setup { ... }
}
```

### Daemon mode (`daemonMode = true`, default)

The first `sudo` invocation installs a LaunchDaemon, bootstraps it, and exits. From then on, launchd manages the process -- auto-start on boot, restart on crash.

Re-running the binary detects whether the daemon is already running and exits as a no-op. If the binary path changed (rebuild, move), the plist is updated and the daemon re-bootstrapped automatically.

To force-overwrite the daemon plist (e.g. after a config change):

```bash
sudo .build/debug/MySetup install-daemon --force
```

To remove the daemon:

```bash
sudo .build/debug/MySetup uninstall-daemon
```

### Inline mode (`daemonMode = false`)

The engine runs directly in the current process. Any previously installed daemon is removed. Useful for development and examples.

Startup sequence: root check -> daemon mode resolution -> load PayloadStore -> load StorageStore -> `onStart()` -> warm up system probes -> seed providers -> first tick -> poll loop.

System probes (SIP status, MDM enrollment) read the machine through a subprocess, which cannot happen inside the synchronous provider path. They serve a cached value and are warmed once before the first tick, so no declaration is ever evaluated against a seed value.

## Requirements

- macOS 15+
- Swift 6.3+

Astrolabe spawns child processes through [swift-subprocess](https://github.com/swiftlang/swift-subprocess), which it pulls in transitively. Consumer packages that need to shell out should depend on it directly -- Astrolabe's `ProcessRunner` is internal.

## AstrolabeUtils

Separate lightweight package for accessing Astrolabe's persistent storage from other processes on the Mac. No dependency on the full framework.

```swift
import AstrolabeUtils

let client = StorageClient()
let browser: String? = client.read("preferredBrowser")
try client.write("preferredBrowser", value: "safari")
```

## Installation

Add Astrolabe as a dependency in your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/photonlines/Astrolabe.git", from: "0.1.0"),
],
targets: [
    .executableTarget(
        name: "MySetup",
        dependencies: ["Astrolabe"]
    ),
]
```

For other processes that only need storage access:

```swift
targets: [
    .executableTarget(
        name: "MyTool",
        dependencies: [
            .product(name: "AstrolabeUtils", package: "Astrolabe"),
        ]
    ),
]
```

## Running

Build and run with root privileges (required for package installation and LaunchDaemon registration):

```bash
swift build
sudo .build/debug/MySetup
```

By default (`daemonMode = true`), the first run installs a LaunchDaemon (`codes.photon.astrolabe`) with `KeepAlive` and `RunAtLoad`, then exits. launchd manages the process from then on. Subsequent runs detect the running daemon and exit immediately.

Astrolabe exposes a subcommand surface built on [swift-argument-parser](https://github.com/apple/swift-argument-parser):

```bash
sudo .build/debug/MySetup                      # default: install daemon or run engine
sudo .build/debug/MySetup install-daemon --force
sudo .build/debug/MySetup uninstall-daemon
sudo .build/debug/MySetup --help               # lists every subcommand, including yours
```

## Custom Commands

Consumer apps can register their own subcommands. When a registered command runs, Astrolabe takes **no framework action** -- no daemon install, no engine tick, no `init()` on your `Astrolabe` type, no `onStart`/`onExit`. Your command gets the process to itself.

Declare a command as an `AsyncParsableCommand` and add it to `commands`:

```swift
import Astrolabe
import ArgumentParser

@main
struct MySetup: Astrolabe {
    var body: some Setup {
        Pkg(.catalog(.homebrew))
        Brew("wget")
    }

    static var commands: [any AsyncParsableCommand.Type] {
        [Status.self, Logout.self]
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show what Astrolabe has installed."
    )

    func run() async throws {
        for (identity, record) in AstrolabeState.payloads() {
            print("\(identity): \(record)")
        }
    }
}

struct Logout: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "logout")

    @Flag(name: .shortAndLong) var force = false

    func run() async throws {
        // app-specific logic; Astrolabe does nothing on its own here
    }
}
```

Invoke:

```bash
sudo .build/debug/MySetup status
sudo .build/debug/MySetup logout --force
sudo .build/debug/MySetup logout --help  # per-subcommand help, auto-generated
```

`@Argument`, `@Option`, `@Flag`, validation, usage text, and `--help` come from swift-argument-parser — the framework's own `install-daemon --force` flag is declared the same way.

`AstrolabeState` exposes read-only accessors safe to call from a command (no engine required):

```swift
AstrolabeState.payloads()           // [(NodeIdentity, PayloadRecord)]
AstrolabeState.identities()         // Set<NodeIdentity>
AstrolabeState.storage("key", as: String.self)  // T?  — reads @Storage values
```

## Self-Update

Astrolabe ships with a built-in self-updater. Set `static var update` on your
conforming type and `install-daemon` provisions a sibling LaunchDaemon
(`<label>.updater`) that polls the configured source, downloads/verifies the
new `.pkg`, and replaces this binary automatically.

```swift
@main
struct MySetup: Astrolabe {
    // Required: stamp the version on every release. CI should bump this.
    static var version: String { "1.2.3" }

    // Opt-in: minimum config.
    static var update: UpdateConfiguration? {
        UpdateConfiguration(.gitHub("acme/mysetup"))
    }

    var body: some Setup { ... }
}
```

The full surface:

```swift
static var update: UpdateConfiguration? {
    UpdateConfiguration(.gitHub("acme/mysetup", asset: .pkg))
        .interval(.hours(1))                       // default: 1 hour
        .channel(.stable)                          // .stable | .prerelease
        .verify(.codesignTeamID("ABCD123456"))     // default: .pkgSignatureRequired
        .allowDowngrade(false)                     // default: false
        .githubToken(token)                        // injected into updater plist
        .preUpdate  { from, to in try await backup() }
        .postUpdate { v in await reportToMDM(v) }
        .onFail     { error in print(error) }
}
```

### Verification options

- `.none` -- skip verification. Development only.
- `.pkgSignatureRequired` *(default)* -- pkg must pass `pkgutil --check-signature`.
- `.codesignTeamID("ABCD123456")` -- pkg must be signed AND the Apple Team ID
  inside the certificate must match exactly. Strongest binding.

### What happens on update

1. Updater fetches the latest release from the source.
2. Compares against `version` parsed as SemVer (refuses downgrades by default).
3. Downloads the `.pkg` to a temp directory, verifies signature.
4. Runs your `preUpdate` hook (errors abort).
5. Runs `/usr/sbin/installer -pkg ... -target /` -- transactional.
6. Runs your `postUpdate` hook.
7. `launchctl kickstart -k system/<main-label>` restarts the main daemon.
8. Updater `execv`s itself so it also runs the new binary.

### CLI

```
sudo mysetup update-status     # show last check / last update / last error
sudo mysetup uninstall-daemon  # removes both daemons
```

### Pinning a tag

```swift
UpdateConfiguration(.gitHub("acme/mysetup", version: .tag("v1.2.3")))
```

Pinned tags mean "install this exact version once if newer, then no-op."
Useful for staged rollouts and emergency rollback channels.

## Examples

See the [`Examples/`](Examples/) directory:

- **BasicSetup** -- minimal configuration installing a few Homebrew packages
- **ConditionalSetup** -- declarations gated on environment values like enrollment status
- **GroupModifiers** -- applying modifiers (drift cadence, environment overrides) to groups of declarations
- **SelfUpdating** -- auto-update from a GitHub release source
