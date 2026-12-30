import Darwin
import Foundation
import NSpaceContracts

/// 传输的进度按文件统计，用户选择和撤销的单位则是顶层项（空目录也算一项）。
struct TransferFeedback {
    let completed: Int
    let skipped: Int
    let failed: Int
    let wasCancelled: Bool
    let allSucceeded: Bool

    init(receipt: OperationReceipt, requested: Int) {
        completed = receipt.transferredItems.count
        skipped = receipt.skippedSources.count
        failed = receipt.failures.count
        wasCancelled = receipt.wasCancelled
        allSucceeded = requested > 0 && completed == requested && skipped == 0 && failed == 0 && !wasCancelled
    }

    func message(move: Bool) -> String {
        if allSucceeded {
            return L10n.f(move ? "toast.movedN" : "toast.copiedN", completed)
        }
        let counts = Self.text(move ? "transfer.moveResult" : "transfer.copyResult", completed, skipped, failed)
        return wasCancelled ? L10n.t("progress.cancelled") + " · " + counts : counts
    }

    static func text(_ key: String, _ args: any CVarArg...) -> String {
        let value = NSLocalizedString(key, tableName: "MoveTransfer", comment: "")
        return args.isEmpty ? value : String(format: value, arguments: args)
    }
}

/// 在排队前记录条目和所在目录。连续移动会改变 ctime，不能据此拒绝前一步的撤销。
struct MoveOrigin: Equatable, Sendable {
    let entry: DirectoryEntryID
    let parent: DirectoryEntryID

    init?(_ url: URL) {
        guard let entry = DirectoryEntryID(url),
              let parent = DirectoryEntryID(url.deletingLastPathComponent(), directory: true) else { return nil }
        self.entry = entry
        self.parent = parent
    }
}

/// 每个反向动作都从上一次的真实落点生成。合并目录中含有别人的文件，不能整目录搬走。
struct MoveStep: Sendable {
    let from: URL
    let to: URL
    let identity: MoveOrigin
    private let parent: DirectoryEntryID

    init?(reversing item: TransferredItem, original: MoveOrigin) {
        let directory = item.source.deletingLastPathComponent()
        guard !item.merged, item.source.standardizedFileURL.path != item.destination.standardizedFileURL.path,
              DirectoryEntryID(directory, directory: true) == original.parent,
              let landed = MoveOrigin(item.destination) else { return nil }
        if landed.entry != original.entry {
            // 只有能确认跨卷时才允许新身份；同卷收到回执前就被替换的对象不能入栈。
            var src = stat(), dst = stat()
            guard stat(directory.path, &src) == 0, lstat(item.destination.path, &dst) == 0,
                  src.st_dev != dst.st_dev else { return nil }
        }
        from = item.destination
        to = item.source
        identity = landed
        parent = original.parent
    }

    struct Changed: ClassifiedError, LocalizedError {
        let errorClass = ErrorClass.external
        var localizedDescription: String { TransferFeedback.text("transfer.moveChanged") }
        var errorDescription: String? { localizedDescription }
    }

    /// 排队前和节点实际执行前都要复查。lstat 也能发现被占用的悬空符号链接。
    func validate(_ source: URL) throws {
        var info = stat()
        guard source == from, MoveOrigin(source) == identity,
              DirectoryEntryID(to.deletingLastPathComponent(), directory: true) == parent,
              lstat(to.path, &info) != 0, errno == ENOENT else { throw Changed() }
    }
}
