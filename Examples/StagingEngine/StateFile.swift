import Astrolabe
import Darwin
import Foundation

extension EnvironmentValues {
    var stagingFiles: ResourceState<[String: String]> { self[StateFile()] }
}

/// `/tmp/astrolabe-staging/state.json`: `{"<name>": "<contents>", …}`.
///
/// The daemon runs as root, so it only trusts the directory and the file when they are real,
/// root-owned, and not writable by group or others, and it only accepts plain file names.
/// Otherwise anyone could make root write files anywhere.
@Resource(.readOnly)
struct StateFile {
    static let kind = "example.stateFile"
    static let directory = "/tmp/astrolabe-staging"
    static let path = "\(directory)/state.json"
    let id = ResourceID("stateFile")
    var checkInterval: Duration { .seconds(1) }

    enum ReadError: Error {
        /// The path doesn't exist, or can't be inspected.
        case missing(String)
        /// Not root-owned, not the expected type, or writable by group or others.
        case untrusted(String)
    }

    func read() throws -> [String: String] {
        try Self.checkTrusted(Self.directory, directory: true)
        try Self.checkTrusted(Self.path, directory: false)
        let data = try Data(contentsOf: URL(fileURLWithPath: Self.path))
        let files = try JSONDecoder().decode([String: String].self, from: data)
        return files.filter { Self.isPlainFileName($0.key) && $0.key.lowercased() != "state.json" }
    }

    static func checkTrusted(_ path: String, directory: Bool) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw ReadError.missing(path) }
        guard isTrusted(info, directory: directory) else { throw ReadError.untrusted(path) }
    }

    static func isTrusted(_ info: stat, directory: Bool) -> Bool {
        info.st_uid == 0 && info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
            && info.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    static func isPlainFileName(_ name: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return !name.isEmpty
            && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy(allowed.contains)
    }
}
