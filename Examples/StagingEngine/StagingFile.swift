import Astrolabe
import Darwin
import Foundation

/// A file with fixed contents. Staging only: not part of the library.
@Resource
struct StagingFile: RemovableResource {
    static let kind = "staging.file"
    let path: String
    let contents: String
    var id: ResourceID { ResourceID("file:\(path)") }
    var checkInterval: Duration { .seconds(1) }

    func satisfied() async throws -> Satisfaction {
        guard try exists() else { return .drifted(reason: "File missing") }
        let actual = try String(contentsOfFile: path, encoding: .utf8)
        return actual == contents ? .satisfied : .drifted(reason: "Contents differ")
    }

    func rollout() async throws -> Satisfaction {
        try await Task.sleep(for: .seconds(10))
        if try await satisfied() == .satisfied { return .satisfied }
        try Task.checkCancellation()
        if contents.hasPrefix("FAIL") { throw StagingError.failRequested(path) }
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
        return try await satisfied()
    }

    func remove() async throws {
        guard try exists() else { return }
        try Task.checkCancellation()
        guard unlink(path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard try !exists() else { throw StagingError.removalFailed }
    }

    private func exists() throws -> Bool {
        let name = (path as NSString).lastPathComponent
        guard path == "\(StateFile.directory)/\(name)", StateFile.isPlainFileName(name),
              name.lowercased() != "state.json" else { throw StateFile.ReadError.untrusted(path) }
        try StateFile.checkTrusted(StateFile.directory, directory: true)
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return false }
            throw StateFile.ReadError.untrusted(path)
        }
        try StateFile.checkTrusted(path, directory: false)
        return true
    }

    static var retryPolicy: RetryPolicy { .rollback() }
}

enum StagingError: Error {
    /// The declared contents start with `FAIL`.
    case failRequested(String)
    case removalFailed
}
