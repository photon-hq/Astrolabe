import Darwin
import Foundation
import Testing
@testable import Astrolabe

struct CLTTriggerTests {
    @Test func aTrustedTriggerLeftAfterInterruptionIsReusedAndRemoved() async throws {
        let directory = try TemporaryDirectory()
        let path = directory.url.appendingPathComponent("trigger").path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        try #require(fd >= 0)
        close(fd)
        var original = stat()
        try #require(lstat(path, &original) == 0)
        let inode = try await SoftwareUpdateCLT.withTrigger(at: path, owner: getuid()) {
            var during = stat()
            try #require(lstat(path, &during) == 0)
            return during.st_ino
        }
        #expect(inode == original.st_ino)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func anActiveTriggerCannotBeClaimedAndThrownWorkCleansUp() async throws {
        struct ListingFailed: Error {}
        let directory = try TemporaryDirectory()
        let path = directory.url.appendingPathComponent("trigger").path
        do {
            try await SoftwareUpdateCLT.withTrigger(at: path, owner: getuid()) {
                await #expect(throws: POSIXError.self) {
                    try await SoftwareUpdateCLT.withTrigger(at: path, owner: getuid()) {
                        Issue.record("A second caller acquired the live trigger")
                    }
                }
                #expect(FileManager.default.fileExists(atPath: path))
                throw ListingFailed()
            }
            Issue.record("Listing failure was not propagated")
        } catch is ListingFailed {}
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func untrustedTriggersAreNeitherUsedNorDeleted() async throws {
        let directory = try TemporaryDirectory()
        let path = directory.url.appendingPathComponent("trigger").path
        let target = directory.url.appendingPathComponent("target")
        try Data().write(to: target)
        func rejected(owner: uid_t = getuid()) async {
            await #expect(throws: POSIXError.self) {
                try await SoftwareUpdateCLT.withTrigger(at: path, owner: owner) {
                    Issue.record("Untrusted trigger accepted")
                }
            }
            var entry = stat()
            #expect(lstat(path, &entry) == 0)
        }
        try #require(symlink(target.path, path) == 0)
        await rejected()
        try #require(unlink(path) == 0)
        try #require(link(target.path, path) == 0)
        await rejected()
        try #require(unlink(path) == 0)
        try #require(mkfifo(path, 0o600) == 0)
        await rejected()
        try #require(unlink(path) == 0)
        try #require(mkdir(path, 0o700) == 0)
        await rejected()
        try #require(rmdir(path) == 0)
        try Data().write(to: URL(fileURLWithPath: path))
        await rejected(owner: getuid() == 0 ? 1 : 0)
        try #require(chmod(path, 0o666) == 0)
        await rejected()
        try #require(chmod(path, 0o644) == 0)
        try Data("not a trigger".utf8).write(to: URL(fileURLWithPath: path))
        await rejected()
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "not a trigger")
        #expect(try Data(contentsOf: target).isEmpty)
    }

    @Test func cleanupDoesNotUnlinkAReplacement() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appendingPathComponent("trigger")
        await #expect(throws: POSIXError(.ESTALE)) {
            try await SoftwareUpdateCLT.withTrigger(at: file.path, owner: getuid()) {
                try Data("replacement".utf8).write(to: file, options: .atomic)
            }
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "replacement")
    }
}
