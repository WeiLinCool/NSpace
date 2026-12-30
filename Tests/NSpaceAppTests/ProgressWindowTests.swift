import AppKit
import Testing
import NSpaceContracts
import NSpaceKernel
import Transfer
@testable import NSpaceApp

@Suite(.serialized)
@MainActor
struct ProgressWindowTests {
    init() { _ = NSApplication.shared }

    private func projection(_ state: RunState, id: UUID = UUID(), kind: OperationSpec.Kind = .move,
                            path: String? = nil, done: Int = 0) -> OperationProjection {
        .init(id: id, kind: kind, state: state, filesDone: done, filesTotal: 1,
              bytesDone: 0, bytesTotal: 0, currentPath: path)
    }

    private func descendants<T: NSView>(_ view: NSView?, _ type: T.Type) -> [T] {
        guard let view else { return [] }
        return [view].compactMap { $0 as? T } + view.subviews.flatMap { descendants($0, type) }
    }

    private func labels(_ view: NSView?) -> String {
        descendants(view, NSTextField.self).filter { !$0.isHidden }.map(\.stringValue).joined(separator: "\n")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func smallMoveDeniedThenExplicitlyRecovered() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("NSpace-R05-\(UUID())", isDirectory: true)
        let folder = root.appendingPathComponent("target", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? fm.removeItem(at: root)
        }
        let source = root.appendingPathComponent("small.txt")
        let target = folder.appendingPathComponent(source.lastPathComponent)
        let bytes = Data("fixture".utf8)
        try bytes.write(to: source)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        try #require(!fm.isWritableFile(atPath: folder.path))

        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let window = try #require(controller.window)
        let kernel = OperationKernel()
        await kernel.register(TransferNode(), for: [.move])
        controller.start(kernel: kernel)
        let spec = OperationSpec(kind: .move, sources: [source], destination: folder)
        let id = await kernel.submit(spec)
        try await waitUntil { !descendants(window.contentView, ProgressFailureView.self).isEmpty }
        let failure = try #require(descendants(window.contentView, ProgressFailureView.self).first)
        let receipt = await kernel.receipt(id)
        let issue = try #require(receipt?.failures.first)
        #expect(issue.url == source)
        #expect(!issue.message.isEmpty)
        #expect(labels(failure).contains(source.lastPathComponent))
        #expect(labels(failure).contains(issue.message))
        #expect(labels(failure).contains(ProgressText.get("recover.transfer")))
        #expect(!window.isVisible)
        #expect(shows == 1)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(!fm.fileExists(atPath: target.path))

        // 超过旧版清空时间，修复权限和确认提示都不应重提命令。
        try await Task.sleep(for: .milliseconds(2150))
        try #require(failure.window === window)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let close = try #require(descendants(failure, NSButton.self).first { $0.toolTip == ProgressText.get("dismiss") })
        close.performClick(nil)
        #expect(descendants(window.contentView, ProgressFailureView.self).isEmpty)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(!fm.fileExists(atPath: target.path))

        let retry = await kernel.submit(spec)
        try await waitUntil { labels(window.contentView).contains(L10n.t("progress.done")) }
        #expect(await kernel.projection(retry)?.state == .completed)
        #expect(try Data(contentsOf: target) == bytes)
        #expect(!fm.fileExists(atPath: source.path))
        #expect(shows == 1)
        #expect(descendants(window.contentView, ProgressFailureView.self).isEmpty)
    }

    @Test func partialBatchShowsActualFailuresAndOnlyDismissesOneRow() throws {
        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let window = try #require(controller.window)
        let root = FileManager.default.temporaryDirectory
        let good = root.appendingPathComponent("done.txt")
        let failures = (1...4).map { n in
            OperationFailure(url: root.appendingPathComponent("bad\(n).txt"), errorClass: .external,
                             message: "reason-\(n)")
        }
        let id = UUID()
        let receipt = OperationReceipt(id: id, filesDone: 73, bytesDone: 0, duration: 0, failures: failures,
            transferredItems: [.init(source: good, destination: root.appendingPathComponent("target/done.txt"))],
            skippedSources: [root.appendingPathComponent("skipped.txt")])
        let failed = projection(.failed(message: "aggregate", errorClass: .external),
                                id: id, kind: .copy, path: good.path, done: 73)
        controller.apply(projection(.failed(message: "separate", errorClass: .transient)))
        controller.apply(failed, receipt: receipt)
        controller.apply(failed, receipt: receipt)
        let rows = descendants(window.contentView, ProgressFailureView.self)
        #expect(rows.count == 2)
        #expect(shows == 2)
        let row = try #require(rows.first { labels($0).contains("bad1.txt") })
        #expect(labels(row).contains(ProgressText.get("partial.copy")))
        #expect(labels(row).contains(ProgressText.counts(receipt)))
        #expect(labels(row).contains("reason-2"))
        #expect(!labels(row).contains("done.txt"))
        #expect(!labels(row).contains("aggregate"))
        let buttons = descendants(row, NSButton.self)
        let details = try #require(buttons.first { $0.title == ProgressText.get("showPaths") })
        details.performClick(nil)
        for failure in failures {
            #expect(labels(row).contains(failure.url.path))
            #expect(labels(row).contains(failure.message))
        }
        #expect(buttons.count == 2)
        try #require(buttons.first { $0.toolTip == ProgressText.get("dismiss") }).performClick(nil)
        controller.apply(failed, receipt: receipt)
        #expect(shows == 2)
        #expect(descendants(window.contentView, ProgressFailureView.self).count == 1)
        #expect(labels(window.contentView).contains("separate"))
        window.close()
        #expect(descendants(window.contentView, ProgressFailureView.self).isEmpty)
        #expect(controller.window === window)
        controller.apply(projection(.failed(message: "next", errorClass: .transient)))
        #expect(shows == 3)
        #expect(labels(window.contentView).contains("next"))
    }

    @Test func closingProgressDoesNotCancelOrReopenOnTheNextTick() async throws {
        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let window = try #require(controller.window)
        let id = UUID()
        controller.apply(projection(.scanning, id: id))
        window.close()
        controller.apply(projection(.running, id: id, path: "still-active.txt"))
        try await Task.sleep(for: .milliseconds(600))
        #expect(shows == 0)
        #expect(labels(window.contentView).contains("still-active.txt"))
        // 交付和真实失败均发生在取消前，不能抹掉任一结果。
        let root = FileManager.default.temporaryDirectory
        let denied = root.appendingPathComponent("denied.txt")
        let receipt = OperationReceipt(id: id, filesDone: 1, bytesDone: 0, duration: 0,
            failures: [.init(url: denied, errorClass: .external, message: "Permission denied")],
            transferredItems: [.init(source: root.appendingPathComponent("done.txt"),
                                     destination: root.appendingPathComponent("moved.txt"))],
            wasCancelled: true)
        controller.apply(projection(.failed(message: "Permission denied", errorClass: .external),
                                    id: id, done: 1), receipt: receipt)
        #expect(shows == 1)
        let text = labels(window.contentView)
        #expect(text.contains(ProgressText.get("partial.move")))
        #expect(text.contains(L10n.t("progress.cancelled")))
        #expect(text.contains("denied.txt"))
        #expect(text.contains("Permission denied"))
        #expect(!text.contains("done.txt"))
    }

    @Test func cancellationAfterDeliveryKeepsCountsWithoutFailureAlert() throws {
        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let root = FileManager.default.temporaryDirectory
        let receipt = OperationReceipt(id: UUID(), filesDone: 0, bytesDone: 0, duration: 0,
            transferredItems: [.init(source: root.appendingPathComponent("folder"),
                                     destination: root.appendingPathComponent("target/folder"))],
            wasCancelled: true)
        controller.apply(projection(.cancelled, id: receipt.id), receipt: receipt)
        let content = try #require(controller.window?.contentView)
        #expect(labels(content).contains(L10n.t("progress.cancelled")))
        #expect(labels(content).contains(ProgressText.counts(receipt)))
        #expect(descendants(content, ProgressFailureView.self).isEmpty)
        #expect(shows == 0)
    }

    @Test func expiryAndBoundDoNotAffectActiveRows() async throws {
        let controller = ProgressWindowController(failureLifetime: .milliseconds(120)) { _ in }
        let window = try #require(controller.window)
        let activeID = UUID()
        controller.apply(projection(.running, id: activeID))
        for i in 1...12 {
            controller.apply(projection(.failed(message: "failure \(i)!", errorClass: .external)))
        }
        for _ in 1...10 { controller.apply(projection(.completed)) }
        window.layoutIfNeeded()
        let failures = descendants(window.contentView, ProgressFailureView.self)
        #expect(failures.count == 8)
        #expect(!labels(window.contentView).contains("failure 1!"))
        let latest = try #require(failures.first { labels($0).contains("failure 12!") })
        #expect(latest.visibleRect.height > 0)
        #expect(window.contentLayoutRect.height <= 360)
        #expect((window.contentView as? NSScrollView)?.hasVerticalScroller == true)
        try await waitUntil { descendants(window.contentView, ProgressFailureView.self).isEmpty }
        let controls = descendants(window.contentView, NSButton.self)
        #expect(controls.contains { $0.toolTip == L10n.t("progress.cancel") && !$0.isHidden })
        controller.apply(projection(.cancelled, id: activeID))
        #expect(labels(window.contentView).contains(L10n.t("progress.cancelled")))
    }

    @Test func fastSuccessCancellationSkipAndSeparatelyReportedFailuresStayQuiet() async throws {
        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let window = try #require(controller.window)
        for state in [RunState.completed, .cancelled] {
            let id = UUID()
            controller.apply(projection(.running, id: id))
            controller.apply(projection(state, id: id))
        }
        let skip = OperationReceipt(id: UUID(), filesDone: 0, bytesDone: 0, duration: 0,
                                    skippedSources: [.temporaryDirectory])
        controller.apply(projection(.completed, id: skip.id), receipt: skip)
        for kind in [OperationSpec.Kind.rename, .extract] {
            controller.apply(projection(.failed(message: "handled", errorClass: .external), kind: kind))
        }
        #expect(labels(window.contentView).contains(ProgressText.counts(skip)))
        #expect(!labels(window.contentView).contains("handled"))
        #expect(descendants(window.contentView, ProgressFailureView.self).isEmpty)
        try await waitUntil { descendants(window.contentView, ProgressRowView.self).isEmpty }
        #expect(shows == 0)
        #expect(labels(window.contentView).contains(L10n.t("progress.empty")))
    }

    @Test func cancelButtonCancelsKernelWithoutShowingFailure() async throws {
        let kernel = OperationKernel()
        await kernel.register(WaitingNode(), for: [.copy])
        var shows = 0
        let controller = ProgressWindowController { _ in shows += 1 }
        let window = try #require(controller.window)
        controller.start(kernel: kernel)
        let id = await kernel.submit(.init(kind: .copy, sources: []))
        try await waitUntil { !descendants(window.contentView, ProgressRowView.self).isEmpty }
        let button = try #require(descendants(window.contentView, NSButton.self).first {
            $0.toolTip == L10n.t("progress.cancel")
        })
        button.performClick(nil)
        #expect(!button.isEnabled)
        try await waitUntil { labels(window.contentView).contains(L10n.t("progress.cancelled")) }
        #expect(await kernel.projection(id)?.state == .cancelled)
        #expect(descendants(window.contentView, ProgressFailureView.self).isEmpty)
        #expect(shows == 0)
    }

    private struct WaitingNode: OperationNode {
        func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
            try await Task.sleep(for: .seconds(10))
            throw CancellationError()
        }
    }
}
