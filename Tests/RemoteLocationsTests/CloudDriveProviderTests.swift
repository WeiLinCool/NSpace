import Foundation
import NSpaceContracts
import Testing
@testable import RemoteLocations

@Suite struct CloudDriveProviderTests {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-cloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func factoryAndTransferReceipts() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = dir.appendingPathComponent("drive", isDirectory: true)
        let sink = dir.appendingPathComponent("sink", isDirectory: true)
        for folder in [drive, sink] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let source = dir.appendingPathComponent("input.txt")
        let bytes = Data("fixture".utf8)
        try bytes.write(to: source)
        let session = RemoteSession(kind: .cloudDrive)
        let settings = try RemoteSettings(kind: .cloudDrive, endpoint: drive)
        #expect(try await session.connect(settings).entries.isEmpty)
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        let put = RemoteTransferNode(session: session, transfer: .upload(source, to: .root))
        let uploaded = try await put.execute(put.spec, context: context)
        #expect(uploaded.bytesDone == Int64(bytes.count) && uploaded.filesDone == 1)
        // Current listing is stale. The provider still must not overwrite.
        await #expect(throws: RemoteError.conflict) { try await put.execute(put.spec, context: context) }
        let listing = try await session.navigate(to: .root)
        let entry = try #require(listing.entries.first)
        let get = RemoteTransferNode(session: session, transfer: .download(entry, to: sink))
        let downloaded = try await get.execute(get.spec, context: context)
        let output = try #require(downloaded.createdURLs.first)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(downloaded.bytesDone == uploaded.bytesDone)
        await session.disconnect()
    }

    @Test func authorizedFolderRoundTrip() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = dir.appendingPathComponent("drive", isDirectory: true)
        let folder = try RemotePath("资料/100% #+")
        let target = drive.appendingPathComponent(folder.components.joined(separator: "/"), isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let provider = CloudDriveProvider()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
        try await provider.connect(RemoteSettings(kind: .cloudDrive, endpoint: drive))
        let folders = try await provider.list(.root)
        #expect(folders.map(\.path) == [folder.parent])
        #expect(folders.first?.isDirectory == true)
        #expect(folders.first?.size == nil)
        #expect(try await provider.list(folder).isEmpty)
        let source = dir.appendingPathComponent("source")
        let bytes = Data(repeating: 0xF1, count: 624_001)
        try bytes.write(to: source)
        let path = try folder.appending("新文件?.bin")
        try await provider.upload(source, to: path)
        let items = try await provider.list(folder)
        let item = try #require(items.first)
        #expect(item.path == path)
        #expect(!item.isDirectory)
        #expect(item.size == Int64(bytes.count))
        #expect(item.modified != nil)
        let result = try await provider.download(item.path, to: dir)
        #expect(result.lastPathComponent == path.name)
        #expect(try Data(contentsOf: result) == bytes)
        try Data().write(to: source)
        await #expect(throws: RemoteError.conflict) { try await provider.upload(source, to: path) }
        await #expect(throws: RemoteError.conflict) { try await provider.download(path, to: dir) }
        #expect(try Data(contentsOf: target.appendingPathComponent(path.name)) == bytes)
        #expect(try Data(contentsOf: result) == bytes)
        let empty = try folder.appending("empty")
        try await provider.upload(source, to: empty)
        let downloaded = try await provider.download(empty, to: dir)
        #expect(try Data(contentsOf: downloaded).isEmpty)
        #expect(try await provider.list(folder).count == 2)
        await provider.disconnect()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func linksAndConflictsDoNotEscapeRoot() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let drive = dir.appendingPathComponent("drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: false)
        let source = dir.appendingPathComponent("outside")
        let marker = Data([17, 54])
        try marker.write(to: source)
        for (name, url) in [("folder", dir), ("file", source), ("broken", dir.appendingPathComponent("absent"))] {
            try fm.createSymbolicLink(at: drive.appendingPathComponent(name), withDestinationURL: url)
        }
        try fm.createDirectory(at: drive.appendingPathComponent("directory"), withIntermediateDirectories: false)
        try Data().write(to: drive.appendingPathComponent("empty"))
        let provider = CloudDriveProvider()
        try await provider.connect(RemoteSettings(kind: .cloudDrive, endpoint: drive))
        #expect(try await Set(provider.list(.root).map(\.name)) == ["directory", "empty"])
        for name in ["folder", "file", "broken", "directory", "empty"] {
            await #expect(throws: RemoteError.conflict) {
                try await provider.upload(source, to: RemotePath(name))
            }
        }
        for name in ["file", "directory", "folder/outside", "broken", "/"] {
            await #expect(throws: RemoteError.invalidPath) {
                try await provider.download(RemotePath(name), to: dir)
            }
        }
        await #expect(throws: RemoteError.invalidPath) {
            try await provider.upload(source, to: RemotePath("folder/leak"))
        }
        await #expect(throws: RemoteError.invalidPath) { try await provider.list(RemotePath("folder")) }
        await #expect(throws: RemoteError.invalidPath) {
            try await provider.upload(drive.appendingPathComponent("file"), to: RemotePath("other"))
        }
        await #expect(throws: RemoteError.notFound) { try await provider.list(RemotePath("missing")) }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("leak").path))
        #expect(try Data(contentsOf: source) == marker)
        #expect(try Data(contentsOf: drive.appendingPathComponent("empty")).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: drive.path).count == 5)
        await provider.disconnect()
    }

    @Test func cancellationAndFailedReconnect() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input")
        try Data([9]).write(to: source)
        let provider = CloudDriveProvider()
        try await provider.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await provider.upload(source, to: RemotePath("cancelled"))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["input"])
        await #expect(throws: RemoteError.invalidPath) {
            try await provider.connect(RemoteSettings(kind: .cloudDrive, endpoint: source))
        }
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }
}
