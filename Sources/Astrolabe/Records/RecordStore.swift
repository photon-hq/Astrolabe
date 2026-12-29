import Darwin
import Foundation

struct Record: Codable, Equatable {
    struct Pending: Codable, Equatable {
        let presence: Presence
        let snapshot: JSONValue
    }

    let kind: String
    var verified: JSONValue?
    var managed: Bool
    var pending: Pending?
}

@MainActor
final class RecordStore {
    enum Failure: Error {
        case unsupportedVersion
        case unreadableStore
        case conflictingRecord
    }

    private struct File: Codable {
        let version: Int
        var records: [String: JSONValue]
    }

    private(set) var records: [String: Record] = [:]
    private var raw: [String: JSONValue] = [:]
    private var original: Data?
    private var writable = false
    let url: URL

    init(url: URL = Persistence.recordsURL) {
        self.url = url
    }

    func load() throws {
        writable = false
        records = [:]
        raw = [:]
        original = nil
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            writable = true
            return
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.version == 1 || file.version == 2 else { throw Failure.unsupportedVersion }
        if file.version == 1 { original = data }
        raw = file.records
        for (key, value) in file.records {
            if case .object(let fields) = value, case .string(let kind) = fields["kind"],
               case .string = fields["hash"], let snapshot = fields["snapshot"], fields["managed"] == nil {
                records[key] = Record(kind: kind, verified: snapshot, managed: false)
            } else if file.version == 2 {
                records[key] = try? JSONDecoder().decode(Record.self, from: JSONEncoder().encode(value))
            }
        }
        writable = true
    }

    func previous(for resource: AnyResource, registry: ResourceRegistry) throws -> AnyResource? {
        let key = resource.id.rawValue
        guard raw[key] != nil else { return nil }
        guard let record = records[key], record.kind == resource.kind else { throw Failure.conflictingRecord }
        func decode(_ snapshot: JSONValue) throws -> AnyResource {
            let decoded = try AnyResource.decode(kind: record.kind, snapshot, registry: registry)
            guard decoded.id == resource.id, decoded.type == resource.type else { throw Failure.conflictingRecord }
            return decoded
        }
        if let pending = record.pending { _ = try decode(pending.snapshot) }
        return try record.verified.map(decode)
    }

    func begin(_ resource: AnyResource) throws {
        let key = resource.id.rawValue
        var record = records[key] ?? Record(kind: resource.kind, managed: false)
        record.pending = try Record.Pending(presence: resource.presence, snapshot: resource.encode())
        try save(record, for: key)
    }

    func verify(_ resource: AnyResource, wrote: Bool) throws {
        let key = resource.id.rawValue
        if resource.presence == .absent {
            try save(nil, for: key)
        } else {
            let managed = wrote || records[key]?.managed == true
            let record = try Record(kind: resource.kind, verified: resource.encode(), managed: managed)
            try save(record, for: key)
        }
    }

    private func save(_ record: Record?, for key: String) throws {
        guard writable else { throw Failure.unreadableStore }
        let encoder = JSONEncoder()
        let encoded = try record.map { try JSONDecoder().decode(JSONValue.self, from: encoder.encode($0)) }
        guard encoded != raw[key] else { return }
        var next = raw
        next[key] = encoded
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(File(version: 2, records: next))
        if let original {
            try Self.replace(original, at: url.appendingPathExtension("v1-\(UUID().uuidString).bak"))
            self.original = nil
        }
        try Self.replace(data, at: url)
        raw = next
        records[key] = record
    }

    private static func replace(_ data: Data, at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")

        try Self.writeDurably(data, to: temporary.path)
        guard rename(temporary.path, url.path) == 0 else {
            let error = Self.posixError()
            unlink(temporary.path)
            throw error
        }
        // Make the rename itself durable. Best effort: the data is already on disk.
        let directoryFD = open(directory.path, O_RDONLY | O_CLOEXEC)
        if directoryFD >= 0 {
            fsync(directoryFD)
            close(directoryFD)
        }
    }

    /// Writes `data` to a new file at `path`, mode 0600, and flushes it to stable storage.
    /// `Data.write(options: .atomic)` alone doesn't fsync.
    private static func writeDurably(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var written = false
        defer {
            close(fd)
            if !written { unlink(path) }
        }

        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, base + offset, buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                offset += count
            }
        }
        // F_FULLFSYNC also flushes the drive's own cache; fall back where it's unsupported.
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
            throw posixError()
        }
        written = true
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
