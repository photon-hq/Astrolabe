import Darwin
import Foundation

struct CLTDirectoryID: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

enum CLTRemovalState: Equatable, Sendable {
    case absent
    case staleReceipts
    case standalone(CLTDirectoryID)
}

extension SoftwareUpdateCLT {
    func removalState() async throws -> CLTRemovalState {
        let receipts = try await receipts()
        guard let target = try Self.standaloneDirectory() else {
            return receipts.isEmpty ? .absent : .staleReceipts
        }
        guard receipts.contains(Self.executablesReceipt), try await installedVersion() != nil else {
            throw CLTError.unsafeRemoval
        }
        let info = try await ProcessRunner.run(Self.pkgutil, arguments: ["--file-info", Self.git], timeout: ProcessRunner.Timeout.probe)
        guard Self.ownsGit(info.standardOutput) else { throw CLTError.unsafeRemoval }
        return .standalone(target)
    }

    static func ownsGit(_ info: String) -> Bool {
        let packages = info.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let field = line.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("pkgid: ") else { return nil }
            return String(field.dropFirst("pkgid: ".count))
        }
        return packages == [executablesReceipt]
    }

    static func allowsRemoval(directory: stat, git: stat, entries: [String: stat]) -> Bool {
        guard directory.st_mode & S_IFMT == S_IFDIR, directory.st_uid == 0, directory.st_mode & 0o022 == 0,
              git.st_mode & S_IFMT == S_IFREG, git.st_mode & 0o111 != 0,
              git.st_uid == 0, git.st_dev == directory.st_dev, entries["usr"] != nil
        else { return false }
        return entries.allSatisfy { name, entry in
            guard entry.st_uid == 0, entry.st_dev == directory.st_dev else { return false }
            if name == ".DS_Store" { return entry.st_mode & S_IFMT == S_IFREG }
            return ["Library", "SDKs", "usr"].contains(name) && entry.st_mode & S_IFMT == S_IFDIR
        }
    }

    private static func standaloneDirectory() throws -> CLTDirectoryID? {
        let directory = open(Self.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw CLTError.unsafeRemoval
        }
        guard let stream = fdopendir(directory) else {
            close(directory)
            throw CLTError.unsafeRemoval
        }
        defer { closedir(stream) }
        var folder = stat()
        var git = stat()
        guard fstat(directory, &folder) == 0,
              fstatat(directory, "usr/bin/git", &git, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw CLTError.unsafeRemoval }
        var entries: [String: stat] = [:]
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw CLTError.unsafeRemoval }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CLTError.unsafeRemoval }
            entries[name] = info
        }
        guard allowsRemoval(directory: folder, git: git, entries: entries) else { throw CLTError.unsafeRemoval }
        return CLTDirectoryID(device: folder.st_dev, inode: folder.st_ino)
    }

    func removeStandalone(_ expected: CLTDirectoryID) throws {
        let parent = open("/Library/Developer", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw CLTError.unsafeRemoval }
        defer { close(parent) }
        var folder = stat()
        var entry = stat()
        guard try Self.standaloneDirectory() == expected,
              fstat(parent, &folder) == 0, folder.st_uid == 0, folder.st_mode & 0o022 == 0,
              folder.st_dev == expected.device,
              fstatat(parent, "CommandLineTools", &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFDIR, entry.st_dev == expected.device, entry.st_ino == expected.inode
        else { throw CLTError.unsafeRemoval }
        try Task.checkCancellation()
        guard removefileat(parent, "CommandLineTools", nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
