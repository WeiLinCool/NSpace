import Foundation
import NSpaceContracts

/// 只读比较 → 逐行选择方向 → UI 确认 → 执行。取消调用方 Task 即可取消。
public enum FolderSyncNode {
    /// 包含隐藏项、空目录和相同项。普通文件按数据内容比较，单纯元数据变化不触发替换。
    /// 两侧均有的目录标为 identical，差异按子路径单列。类型冲突、链接、特殊文件和跨卷
    /// 挂载点不下钻。读取失败抛 FolderSyncError，取消抛 CancellationError。
    @concurrent public static func compare(
        left: URL, right: URL,
        progress: @Sendable (FolderSyncProgress) -> Void = { _ in }
    ) async throws -> FolderSyncPreview {
        try Comparison.run(left: left, right: right, progress: progress)
    }

    /// selections 以预览的 relativePath 为键，缺省跳过。目录行仅建目录，选子项会补齐缺失父目录。
    /// confirmed 必须显式为 true。仅 .different 普通文件可在另行允许 replaceExisting 时替换。
    /// 从不删除多余项。无效请求或根已变更抛 FolderSyncError，逐项错误、取消和已完成项见回执。
    @concurrent public static func execute(
        _ preview: FolderSyncPreview,
        selections: [String: FolderSyncDirection],
        confirmed: Bool,
        replaceExisting: Bool = false,
        progress: @Sendable (FolderSyncProgress) -> Void = { _ in }
    ) async throws -> FolderSyncReceipt {
        try Execution.run(preview, selections: selections, confirmed: confirmed,
                          replaceExisting: replaceExisting, progress: progress)
    }
}

public enum FolderSyncDirection: Sendable, Equatable, CaseIterable {
    case skip, leftToRight, rightToLeft
}

public enum FolderSyncSide: Sendable, Equatable {
    case left, right
}

public enum FolderSyncDifference: Sendable, Equatable {
    case leftOnly, rightOnly, different, identical, typeConflict, unsupported
}

public struct FolderSyncItem: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case file, directory, symlink, other }
    public let kind: Kind
    public let size: Int64
    public let modified: Date
}

public struct FolderSyncEntry: Sendable, Identifiable {
    public var id: String { relativePath }
    public let relativePath: String
    public let left: FolderSyncItem?
    public let right: FolderSyncItem?
    public let difference: FolderSyncDifference
    /// 大小写别名仍为不可同步的 unsupported，保留具体原因供预览和回执使用。
    public let ambiguousName: Bool
    /// 暂存名和实际文件身份同时匹配。仍显示在比较中，不参与批量勾选。
    public internal(set) var isSyncArtifact = false

    public func canSync(_ direction: FolderSyncDirection) -> Bool {
        switch direction {
        case .skip: true
        case .leftToRight: difference == .leftOnly || difference == .different
        case .rightToLeft: difference == .rightOnly || difference == .different
        }
    }
}

public struct FolderSyncPreview: Sendable {
    public let left: URL
    public let right: URL
    public let entries: [FolderSyncEntry]
    let snapshot: Snapshot
}

public struct FolderSyncProgress: Sendable {
    public enum Phase: Sendable { case comparing, executing }
    public let phase: Phase
    public let relativePath: String
    public let completed: Int
    /// 比较期间总数未知，值为 0。执行期间按显式选择的非 skip 行计数。
    public let total: Int
    /// 比较时为已读取量，执行时为已暂存量（可能含之后失败的行）。成功量以回执为准。
    public let bytesCompleted: Int64
    public let bytesTotal: Int64
    /// 已交换，此时取消仅停止后续行，当前行仍要完成核验。
    public internal(set) var verifyingReplacement = false
}

public struct FolderSyncDirectoryNotice: Sendable {
    public let path: String
    public let side: FolderSyncSide
}

public struct FolderSyncReceipt: Sendable {
    /// 成功行的相对路径（包括完成属性恢复的显式目录）。取消时尚未处理完的行不计入下列三组。
    public let completed: [String]
    /// 有显式选择但不可执行的路径及原因。未选择或 .skip 的行不计入。
    public let skipped: [FolderSyncError]
    /// 包括新目录属性恢复、替换后旧文件清理失败。是否已写入以各项 writeState 为准。
    public let failures: [FolderSyncError]
    public let cancelled: Bool
    /// 已确认写入的文件字节，包括替换成功但清理旧文件失败的项。
    public let bytesCopied: Int64
    /// 不含隐式创建的父目录，和核对页、执行进度使用同一口径。
    public let selectedCount: Int
    public var selectedFailureCount: Int { failures.count { !$0.isImplicitParent } }
    public var directoryWarningCount: Int { failures.count { $0.isImplicitParent } + unfinishedDirectories.count }
    /// 取消或子项失败后，已创建但未恢复属性的目录。
    public let unfinishedDirectories: [FolderSyncDirectoryNotice]
}

public struct FolderSyncCleanupIssue: Sendable {
    /// 能核实身份时为残留位置，否则仅作核查线索。
    public let path: String
    public let verified: Bool
    public let code: Int32?
}

public struct FolderSyncError: ClassifiedError, LocalizedError {
    public enum Reason: Sendable, Equatable {
        case unspecified, nonLocalFolder, overlappingRoots, ambiguousName, changed
        case unconfirmed, invalidSelection, invalidDirection, replacementDenied
        case system(Int32)
        /// 交换后核实过原件身份的完整路径，与出错行的相对路径分开保存。
        case targetChanged(original: String), originalRetained(original: String)
        /// 无法确认暂存名仍指向原件，不能把候选位置说成恢复地址。
        case replacementUnverified(candidate: String)
    }

    /// 仅描述此目标项。之前已完成的行、自动补齐的父目录不在此列。
    public enum WriteState: Sendable, Equatable {
        case notWritten, rolledBack, replaced, replacementUnverified, directoryCreated
    }

    public let errorClass: ErrorClass
    public let localizedDescription: String
    public private(set) var path: String?
    public let reason: Reason
    public private(set) var writeState: WriteState
    /// 目标目录已经建好，但属性未能安全恢复。reason 保留底层原因，path 也可能是隐式父目录。
    public let directoryMetadataFailed: Bool
    /// 比较错误指读取侧，逐行执行错误指写入目标侧。
    public internal(set) var side: FolderSyncSide?
    public internal(set) var cleanupIssue: FolderSyncCleanupIssue?
    public internal(set) var isImplicitParent = false
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ message: String, path: String? = nil,
         reason: Reason = .unspecified, writeState: WriteState = .notWritten, directoryMetadataFailed: Bool = false) {
        self.errorClass = cls
        localizedDescription = message
        self.path = path
        self.reason = reason
        self.writeState = writeState
        self.directoryMetadataFailed = directoryMetadataFailed
    }

    func at(_ path: String, writeState: WriteState? = nil) -> Self {
        var result = self
        result.path = path
        result.writeState = writeState ?? self.writeState
        return result
    }

    func directoryMetadataError(at path: String) -> Self {
        Self(errorClass, "目录已创建，未能恢复目录属性：\(localizedDescription)", path: path,
             reason: reason, writeState: .directoryCreated, directoryMetadataFailed: true)
    }
}
