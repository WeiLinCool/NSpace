import Foundation
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

/// No windows, timers, network, or account access. Exercise the same start decision
/// and kernel as the window, with explicit control over AppKit's completion ordering.
@MainActor
@Suite struct RemoteTransferPickerTests {
    @Test(arguments: [true, false])
    func confirmedUploadDownloadAndConflicts(stillAttached: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-remote-picker-\(UUID())", isDirectory: true)
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("sample.txt")
        let data = Data("picker fixture".utf8)
        try data.write(to: source, options: .withoutOverwriting)

        let picker = RemoteTransferPicker()
        let session = RemoteSession(provider: PickerDrive())
        _ = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: directory))
        var starts = 0
        func confirm(_ transfer: RemoteTransferNode.Transfer) async throws -> RemoteTransferRunner.Outcome {
            let panel = NSObject()
            let request = try #require(picker.begin(sheet: panel, session: session, generation: 1))
            var attached: NSObject? = panel
            func complete() -> Bool {
                picker.claimStart(completing: request, attachedSheet: attached, session: session,
                                  generation: 1, busy: false)
            }
            if !stillAttached { attached = nil }
            try #require(complete())
            starts += 1
            #expect(!complete())
            attached = nil
            defer { #expect(!complete()) }
            return try await RemoteTransferRunner.run(transfer, in: session)
        }

        let upload = RemoteTransferNode.Transfer.upload(source, to: .root)
        guard case .uploaded(let listing?) = try await confirm(upload) else {
            Issue.record("The confirmed upload did not refresh the listing")
            return
        }
        let item = try #require(listing.entries.first)
        let download = RemoteTransferNode.Transfer.download(item, to: downloads)
        _ = try await confirm(download)
        let target = downloads.appendingPathComponent(item.name)
        #expect(try Data(contentsOf: target) == data)

        let existing = Data("keep this".utf8)
        try existing.write(to: target)
        do { _ = try await confirm(download); Issue.record("missing download conflict") }
        catch RemoteError.conflict {}
        #expect(try Data(contentsOf: target) == existing)
        do { _ = try await confirm(upload); Issue.record("missing upload conflict") }
        catch RemoteError.conflict {}
        #expect(starts == 4)
        await session.disconnect()
    }

    @Test func onlyTheSheetInstalledAtPresentationMayRemainAttached() throws {
        let picker = RemoteTransferPicker()
        let session = RemoteSession(kind: .cloudDrive)
        let panel = NSObject()
        let host = NSObject()
        let other = NSObject()
        let first = try #require(picker.begin(sheet: panel, session: session, generation: 1))
        picker.didPresent(host, for: first)
        #expect(picker.claimStart(completing: first, attachedSheet: host, session: session,
                                  generation: 1, busy: false))
        let second = try #require(picker.begin(sheet: panel, session: session, generation: 1))
        picker.didPresent(host, for: second)
        picker.didPresent(other, for: first)
        #expect(!picker.claimStart(completing: second, attachedSheet: other, session: session,
                                   generation: 1, busy: false))
    }

    @Test func cancelledClosedOrSupersededPanelsNeverStart() throws {
        let picker = RemoteTransferPicker()
        let panel = NSObject()
        let other = NSObject()
        let session = RemoteSession(kind: .cloudDrive)
        let replacement = RemoteSession(kind: .cloudDrive)
        func begin() throws -> RemoteTransferPicker.Request {
            try #require(picker.begin(sheet: panel, session: session, generation: 1))
        }
        func claim(_ request: RemoteTransferPicker.Request?, sheet: NSObject? = nil,
                   current: RemoteSession? = nil, generation: Int = 1, busy: Bool = false) -> Bool {
            picker.claimStart(completing: request, attachedSheet: sheet, session: current ?? session,
                              generation: generation, busy: busy)
        }
        let cancelled = try begin()
        #expect(picker.begin(sheet: other, session: session, generation: 1) == nil)
        #expect(!claim(nil)) // another action between detachment and completion
        picker.cancel(cancelled)
        #expect(!claim(cancelled))
        let closed = try begin()
        picker.invalidate()
        let next = try begin()
        picker.cancel(closed)
        #expect(!claim(closed))
        #expect(claim(next, sheet: panel))
        #expect(!claim(next))
        #expect(try !claim(begin(), current: replacement))
        #expect(try !claim(begin(), generation: 2))
        #expect(try !claim(begin(), busy: true))
        let blocked = try begin()
        #expect(!claim(blocked, sheet: other))
        #expect(!claim(blocked))
        #expect(!claim(nil, sheet: panel))
        #expect(claim(nil))
    }
}

private actor PickerDrive: RemoteProvider {
    private var files: [RemotePath: Data] = [:]
    func connect(_ settings: RemoteSettings) {}
    func disconnect() { files.removeAll() }
    func list(_ directory: RemotePath) -> [RemoteEntry] {
        files.keys.map { RemoteEntry(path: $0, isDirectory: false) }
    }
    func upload(_ file: URL, to destination: RemotePath) throws {
        guard files[destination] == nil else { throw RemoteError.conflict }
        files[destination] = try Data(contentsOf: file)
    }
    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        guard let data = files[path] else { throw RemoteError.notFound }
        return try await RemoteLocalFiles.download(path, to: directory) { temporary in
            try data.write(to: temporary, options: .withoutOverwriting)
        }
    }
}
