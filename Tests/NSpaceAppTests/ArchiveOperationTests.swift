import AppKit
import ArchiveEngine
import NSpaceContracts
import NSpaceKernel
import Testing
@testable import NSpaceApp

private actor ArchiveRecordingNode: OperationNode {
    private(set) var extracted: [URL] = []
    private(set) var trashed: [URL] = []

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        if spec.kind == .trash {
            trashed += spec.sources
            return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0, duration: 0)
        }
        extracted += spec.sources
        return try await ArchiveEngineNode().execute(spec, context: context)
    }
}

@MainActor
private final class ArchiveMenuPane: NSViewController, FilePaneContent {
    var selectedItems: [FileItem] = []
    var selectedURLs: [URL] { selectedItems.map(\.url) }
    var currentDirectory: URL { model.directory }
    var coordinator: FileOpsCoordinator?
    var isPaneActiveProvider: (() -> Bool)?
    let model: DirectoryViewModel
    let isEditingName = false, hasOtherPane = false, isGrouped = false
    init(directory: URL) {
        model = DirectoryViewModel(directory: directory)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    func focusFileView() {}
    func selectAllItems() {}
    func renameSelection() {}
    func open(_ item: FileItem) { Issue.record("unexpected open") }
    func toggleQuickLook(_ sender: Any?) {}
    func prepareReveal(_ url: URL, rename: Bool, focus: Bool) {}
    func takePendingReveal() -> (url: URL, rename: Bool)? { nil }
}

@MainActor @Suite(.serialized)
struct ArchiveOperationTests {
    private func fixture() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-archive-actions-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    private func archive(in dir: URL, password: String? = nil) throws -> URL {
        let folder = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: folder.appendingPathComponent("file"))
        let process = Process()
        process.currentDirectoryURL = dir
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q"] + (password.map { ["-P", $0] } ?? []) + ["good.zip", "docs/file"]
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return dir.appendingPathComponent("good.zip")
    }

    @Test func rejectDirectoryLinkAndReplacedSelectionBeforeSubmission() async throws {
        _ = NSApplication.shared
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try archive(in: dir)
        let folder = dir.appendingPathComponent("plan.zip")
        let link = dir.appendingPathComponent("alias.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: file, to: dir.appendingPathComponent("plan.zip.zip"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        func item(_ url: URL) -> FileItem {
            // 模拟目录扫描元数据不全，必须再查文件系统。
            FileItem(url: url, name: url.lastPathComponent, isDirectory: false, isPackage: false,
                     isSymlink: false, isHidden: false, size: nil, modified: nil, created: nil, contentTypeID: nil)
        }
        for url in [folder, link, dir.appendingPathComponent("missing.zip")] {
            #expect(!item(url).isArchive)
            #expect(!ArchiveBrowserController.canBrowse([item(url)]))
            #expect(ArchiveSource.archives(in: [item(url)]).isEmpty)
        }
        let pane = ArchiveMenuPane(directory: dir)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        pane.view = NSView(frame: window.contentView?.bounds ?? .zero)
        window.contentViewController = pane
        defer { window.close() }
        pane.selectedItems = [item(folder), item(link)]
        let invalidMenu = FileContextMenuBuilder.menu(selection: pane.selectedItems, directory: dir, target: pane)
        #expect(!invalidMenu.items.contains { $0.action == NSSelectorFromString("extractItems:") })
        pane.selectedItems = [item(file), item(dir.appendingPathComponent("docs/file"))]
        let menu = FileContextMenuBuilder.menu(selection: pane.selectedItems, directory: dir, target: pane)
        let command = try #require(menu.items.first { $0.action == NSSelectorFromString("extractItems:") })
        let validator = try #require(command.target as? any NSMenuItemValidation)
        #expect(validator.validateMenuItem(command))
        pane.selectedItems = [item(folder)]
        #expect(!validator.validateMenuItem(command))
        pane.selectedItems = [item(file), item(dir.appendingPathComponent("docs/file"))]
        let snapshot = ArchiveSource.archives(in: [item(file), item(folder), item(link)])
        try #require(snapshot.count == 1)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        #expect(!validator.validateMenuItem(command))
        let kernel = OperationKernel(), recorder = ArchiveRecordingNode()
        await kernel.register(recorder, for: [.extract, .trash])
        let grid = PaneGridController(initialDirectory: dir)
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        let result = await coordinator.startExtraction(snapshot, options: .init(), keepArchive: false).value
        #expect(result.failed.count == 1)
        #expect(result.retry.isEmpty && !result.canRemoveOriginals)
        #expect(await recorder.extracted.isEmpty)
        #expect(await recorder.trashed.isEmpty)
    }

    @Test func partialFailureRetryDoesNotReplayPublishedArchive() async throws {
        _ = NSApplication.shared
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = try archive(in: dir), bad = dir.appendingPathComponent("bad.zip")
        try Data("bad".utf8).write(to: bad)
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let kernel = OperationKernel(), recorder = ArchiveRecordingNode()
        await kernel.register(recorder, for: [.extract, .trash])
        let grid = PaneGridController(initialDirectory: dir)
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        let sources = try [good, bad].map { try #require(ArchiveSource($0)) }
        let options = ArchiveOptions(extractInto: out)
        let report = await coordinator.startExtraction(sources, options: options, keepArchive: false).value
        #expect(report.outputCount == 1)
        #expect(report.retry.map(\.url) == [bad])
        #expect(!report.canRemoveOriginals)
        let alert = FileOpsCoordinator.extractionAlert(report, total: 2, retry: report.retry)
        #expect(alert.informativeText.contains("bad.zip"))
        #expect(alert.buttons.map(\.title) == [L10n.t("menu.closeWindow"), L10n.t("archive.retryFailed"), L10n.t("menu.browseArchive")])
        #expect(!alert.window.isVisible)
        _ = await coordinator.startExtraction(report.retry, options: options, keepArchive: true).value
        #expect(await recorder.extracted == [good, bad, bad])
        #expect(await recorder.trashed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["docs"])
        #expect(try Data(contentsOf: out.appendingPathComponent("docs/file")) == Data("payload".utf8))
        let success = FileOpsCoordinator.ExtractionReport(entries: [try #require(report.entries.first)])
        #expect(success.canRemoveOriginals)
        try Data("replacement".utf8).write(to: good, options: .atomic)
        #expect(!success.canRemoveOriginals)
    }

    @Test func extractTerminalStatesRestoreTableAndResponderChain() async throws {
        _ = NSApplication.shared
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try archive(in: dir)
        let listing = try await ArchiveEngineNode().browse(file)
        do {
            _ = try await ArchiveEngineNode().extractSelected(["docs"], from: listing, to: dir, maxBytes: 1)
            Issue.record("byte limit ignored")
        } catch {
            let feedback = ArchiveBrowserController.Operation.extract(encrypted: false).feedback(for: error)
            #expect(feedback.message == L10n.t("archive.browser.limit.bytes"))
        }
        let controller = ArchiveBrowserController(archive: file, shortcut: { _ in ("", []) })
        let panel = NSPanel(contentRect: controller.view.frame, styleMask: [.titled, .resizable],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        defer { panel.close() }
        try #require(controller.tryToPerform(NSSelectorFromString("refresh:"), with: nil))
        await controller.work?.value
        let table = controller.table
        try #require(table.numberOfRows == 1)
        table.selectRowIndexes([0], byExtendingSelection: false)
        for mode in ["error", "cancel", "success"] {
            let out = dir.appendingPathComponent(mode)
            if mode != "error" { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false) }
            controller.extractSelection(["docs"], from: listing, to: out, password: nil)
            let task = try #require(controller.work)
            if mode == "cancel" { task.cancel() }
            await task.value
            #expect(!panel.isVisible && panel.firstResponder === table)
            #expect(table.selectedRowIndexes == [0] && table.isEnabled)
            #expect(panel.firstResponder?.tryToPerform(NSSelectorFromString("goDownFolder:"), with: nil) == true)
            #expect(panel.firstResponder?.tryToPerform(NSSelectorFromString("goUpFolder:"), with: nil) == true)
            #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("good/docs/file").path) == (mode == "success"))
        }
    }

    @Test func encryptedFailureCanBeRecoveredWithoutTouchingOriginals() async throws {
        _ = NSApplication.shared
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try archive(in: dir, password: "fixture-only")
        let original = try Data(contentsOf: file)
        let kernel = OperationKernel(), recorder = ArchiveRecordingNode()
        await kernel.register(recorder, for: [.extract, .trash])
        let grid = PaneGridController(initialDirectory: dir)
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        let source = try #require(ArchiveSource(file))
        let result = await coordinator.startExtraction([source], options: .init(), keepArchive: false).value
        let alert = FileOpsCoordinator.extractionAlert(result, total: 1, retry: result.retry)
        #expect(alert.informativeText.contains("good.zip"))
        #expect(alert.buttons.last?.title == L10n.t("menu.browseArchive"))
        #expect(await recorder.trashed.isEmpty)
        let listing = try await ArchiveEngineNode().browse(file)
        let navigation = ArchiveBrowserNavigation(listing)
        #expect(navigation.requiresPassword(for: [0]))
        let controller = ArchiveBrowserController(archive: file, shortcut: { _ in ("", []) })
        let panel = NSPanel(contentRect: controller.view.frame, styleMask: .titled, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        defer { panel.close() }
        try #require(controller.tryToPerform(NSSelectorFromString("refresh:"), with: nil))
        await controller.work?.value
        controller.table.selectRowIndexes([0], byExtendingSelection: false)
        for key in ["wrong", "fixture-only"] {
            controller.extractSelection(["docs"], from: listing, to: dir, password: key)
            await controller.work?.value
            #expect(panel.firstResponder === controller.table && controller.table.selectedRow == 0)
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("good").path) == (key == "fixture-only"))
        }
        #expect(try Data(contentsOf: dir.appendingPathComponent("good/docs/file")) == Data("payload".utf8))
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func immediateFailureRequestsFeedbackWithoutOrderingAWindow() {
        _ = NSApplication.shared
        var shown = 0
        let progress = ProgressWindowController { _ in shown += 1 }
        for kind in [OperationSpec.Kind.compress, .batchRename] {
            progress.apply(OperationProjection(id: UUID(), kind: kind,
                state: .failed(message: "fixture", errorClass: .external), filesDone: 0, filesTotal: 1,
                bytesDone: 0, bytesTotal: 0, currentPath: nil))
        }
        #expect(shown == 2)
        #expect(progress.window?.isVisible == false)
    }
}
