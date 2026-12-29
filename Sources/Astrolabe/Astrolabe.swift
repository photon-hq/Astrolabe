import ArgumentParser
import Darwin
import Foundation

/// A declarative macOS configuration. The root component; like SwiftUI's `App`.
///
/// `body` reads a typed `@Environment` snapshot. Resources and probes read the Mac on their
/// own schedules. Closing a branch pauses management without uninstalling its resources.
///
/// ```swift
/// @main
/// struct StagingApp: Astrolabe {
///     @Environment(\.commandLineTools) var tools
///
///     var body: some Component {
///         CommandLineTools()
///         if tools.isReady { Homebrew(owner: "ops") }
///     }
/// }
/// ```
///
/// Resource types aren't listed: `@Resource` records each one in the binary, and the engine
/// finds them all at launch.
@MainActor
public protocol Astrolabe: Component, SendableMetatype {
    init()

    /// Telemetry sink for operational events.
    ///
    /// Default: `NoopAstrolabeTelemetry()` — Astrolabe sends no telemetry.
    /// Override with `SignozAstrolabeTelemetry(...)` to opt in.
    static var telemetry: AstrolabeTelemetry { get }
}

extension Astrolabe {
    public static var telemetry: AstrolabeTelemetry { NoopAstrolabeTelemetry() }

    /// Entry point called by the Swift runtime when this type is marked `@main`.
    public static func main() async throws {
        guard getuid() == 0 else {
            throw AstrolabeError.notRunningAsRoot
        }
        await AstrolabeRoot<Self>.main(Array(CommandLine.arguments.dropFirst()))
    }
}

public enum AstrolabeError: Error, Sendable {
    case notRunningAsRoot
    case daemonInstallFailed(String)
}
