import Foundation
import Testing
@testable import RemoteLocations

@Suite struct RemoteContractTests {
    @Test func slashBeforeCombiningMarkIsStillASeparator() throws {
        let names = ["\u{301}folder", "\u{301}file"]
        let path = try RemotePath.root.appending(names[0]).appending(names[1])
        #expect(try RemotePath(path.path) == path)
        #expect(try RemotePath(names.joined(separator: "/")) == path)
        #expect(try RemotePath(path.path).components.map { Data($0.utf8) } == names.map { Data($0.utf8) })
        for value in ["/\u{301}a//b", "/\u{301}a/..", "/\u{301}a/%252e%252e", "a/\u{301}%2Fb", "a/\u{301}\\b"] {
            #expect(throws: RemoteError.invalidPath) { try RemotePath(value) }
        }
        #expect(throws: RemoteError.invalidPath) { try RemotePath.root.appending("a/\u{301}b") }
    }

    @Test func pathsStayRelativeToOneRoot() throws {
        let folder = try RemotePath("/资料/space here")
        let file = try folder.appending("100% #1.txt")
        #expect(file.path == "/资料/space here/100% #1.txt")
        #expect(file.parent == folder)
        #expect(try RemotePath(file.path) == file)
        #expect(RemotePath.root.parent == .root)
        #expect(try RemotePath("") == .root)
        for value in ["//", "a/", "a//b", "/../a", ".", "a/./b", "%252e%252e", "a%2fb",
                      "a\\b", "x\0y", "x\r\nnoop"] {
            #expect(throws: RemoteError.invalidPath) { try RemotePath(value) }
        }
        for value in ["", "/", "x/y", "a/\u{301}b", "..", "%5C"] {
            #expect(throws: RemoteError.invalidPath) { try folder.appending(value) }
        }
    }

    @Test func endpointsDoNotCarryCredentialsOrEscape() throws {
        for value in ["https://user:pass@example.invalid", "https://example.invalid/?key=value",
                      "https://example.invalid/#unsafe", "https://example.invalid:65536",
                      "http://example.invalid/", "https://example.invalid/%2E%2E/home",
                      "https://example.invalid/a%2Fb/", "https://example.invalid/a//b",
                      "https://example.invalid/%252e%252e", "file:///fake"] {
            let url = try #require(URL(string: value))
            #expect(throws: RemoteError.self) { try RemoteSettings(kind: .webDAV, endpoint: url) }
        }
        let url = try #require(URL(string: "https://example.invalid/user%20space/"))
        #expect(throws: RemoteError.invalidSettings) {
            try RemoteSettings(kind: .cloudDrive, endpoint: url, token: "a\r\nb")
        }
        #expect(throws: RemoteError.invalidSettings) { try RemoteSettings(kind: .ftp, endpoint: url) }
        let settings = try RemoteSettings(kind: .s3, endpoint: url, username: "fixture-id",
                                          password: "fixture-secret", token: "fixture-token")
        var reflection = ""
        dump(settings, to: &reflection)
        for output in [settings.description, String(reflecting: settings), reflection] {
            #expect(!output.contains("fixture"))
            #expect(!output.contains("example.invalid"))
        }
    }

    @Test func exclusiveDownloadAndConflictRace() async throws {
        let dir = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try RemotePath("/sub/资料.txt")
        let first = try await RemoteLocalFiles.download(path, to: dir) { temporary in
            try Data([1]).write(to: temporary, options: .withoutOverwriting)
        }
        #expect(first.lastPathComponent == path.name)
        await #expect(throws: RemoteError.conflict) {
            try await RemoteLocalFiles.download(path, to: dir) { _ in Issue.record("staged over a file") }
        }
        #expect(try Data(contentsOf: first) == Data([1]))
        let other = dir.appendingPathComponent("late")
        await #expect(throws: RemoteError.conflict) {
            try await RemoteLocalFiles.download(RemotePath("late"), to: dir) { temporary in
                try Data([2]).write(to: temporary)
                try Data([3]).write(to: other, options: .withoutOverwriting)
            }
        }
        #expect(try Data(contentsOf: other) == Data([3]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }

    @Test func failureAndCancellationLeaveNoPartialFile() async throws {
        let dir = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try RemotePath("unfinished")
        await #expect(throws: RemoteError.timeout) {
            try await RemoteLocalFiles.download(path, to: dir) { temporary in
                try Data([1]).write(to: temporary)
                throw RemoteError.timeout
            }
        }
        let task = Task {
            try await RemoteLocalFiles.download(path, to: dir) { temporary in
                try Data([1]).write(to: temporary)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func rejectLinksDirectoriesAndEmptyConflicts() async throws {
        let dir = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("empty")
        try Data().write(to: file)
        try RemoteLocalFiles.validateUpload(file)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("folder"),
                                                withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("broken"),
                                                  withDestinationURL: dir.appendingPathComponent("missing"))
        #expect(throws: RemoteError.invalidPath) { try RemoteLocalFiles.validateUpload(link) }
        #expect(throws: RemoteError.invalidPath) { try RemoteLocalFiles.validateUpload(dir) }
        for item in ["empty", "link", "folder", "broken"] {
            await #expect(throws: RemoteError.conflict) {
                try await RemoteLocalFiles.download(RemotePath(item), to: dir) { _ in Issue.record("conflict") }
            }
        }
        await #expect(throws: RemoteError.localIO) {
            try await RemoteLocalFiles.download(RemotePath("bad"), to: dir) { temporary in
                try FileManager.default.createSymbolicLink(at: temporary, withDestinationURL: file)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 4)
    }

    static func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }
}
