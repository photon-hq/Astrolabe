import Darwin
import Foundation
import Testing
@testable import StagingEngine

struct StagingFileTests {
    @Test func aDirectoryOrLinkIsNeverAWritableStagingFileEvenWhenOwnedByRoot() throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appendingPathComponent("original")
        let link = directory.url.appendingPathComponent("link")
        try Data("safe".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for url in [directory.url, link, file] {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            info.st_uid = 0
            info.st_mode &= ~mode_t(0o022)
            #expect(StateFile.isTrusted(info, directory: false) == (url == file))
            #expect(StateFile.isTrusted(info, directory: true) == (url == directory.url))
            info.st_mode |= 0o002
            #expect(!StateFile.isTrusted(info, directory: false))
        }
    }

    @Test func pathsOutsideTheStagingDirectoryCannotBeReadOrRemoved() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appendingPathComponent("original")
        try Data("safe".utf8).write(to: file)
        let resource = StagingFile(path: file.path, contents: "other")
        await #expect(throws: StateFile.ReadError.self) { try await resource.satisfied() }
        await #expect(throws: StateFile.ReadError.self) { try await resource.remove() }
        #expect(try Data(contentsOf: file) == Data("safe".utf8))
        #expect(!StateFile.isPlainFileName("../target"))
        #expect(!StateFile.isPlainFileName(".hidden"))
        #expect(!StateFile.isPlainFileName("dir/name"))
    }
}
