import Foundation
import Testing
@testable import Astrolabe

/// A temporary directory removed when the fixture goes out of scope.
struct TemporaryDirectory: ~Copyable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astrolabe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var recordsURL: URL { url.appendingPathComponent("records.json") }
}

/// Polls `condition` on the main actor until it holds, recording an issue after `timeout`.
@MainActor
func eventually(
    _ description: String = "condition",
    timeout: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("timed out waiting for \(description)", sourceLocation: sourceLocation)
            return
        }
        await realSleep(.milliseconds(1))
    }
}
