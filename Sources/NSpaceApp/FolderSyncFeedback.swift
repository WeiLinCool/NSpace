import Darwin
import Foundation
import FolderSyncEngine

enum SyncText {
    static func get(_ key: String, _ args: any CVarArg...) -> String {
        let value = NSLocalizedString(key, tableName: "FolderSync", comment: "")
        return args.isEmpty ? value : String(format: value, arguments: args)
    }
}

/// 对话框显示本地化的处理建议。引擎原文只作为可展开、可复制的诊断保留，不参与原因判断。
struct FolderSyncFeedback {
    let summary: String
    let details: String
    let diagnostics: String

    init(summary: String, details: String = "", diagnostics: String = "") {
        self.summary = summary
        self.details = details
        self.diagnostics = diagnostics
    }

    func text(showDiagnostics: Bool) -> String {
        [summary, details, showDiagnostics ? diagnostics : ""]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    static func failure(_ error: any Error, comparing: Bool) -> Self {
        guard let issue = error as? FolderSyncError else {
            return Self(summary: L10n.t("folderSync.failed"), diagnostics: error.localizedDescription)
        }
        let details = [location(issue), comparing ? nil : effect(issue)].compactMap { $0 }.joined(separator: "\n")
        return Self(summary: advice(issue.reason), details: details,
                    diagnostics: diagnostic(issue))
    }

    static func result(_ receipt: FolderSyncReceipt, copied: String,
                       review: FolderSyncSelection.Review? = nil) -> Self {
        let prefix = receipt.cancelled ? L10n.t("progress.cancelled") + " · " : ""
        var summary = SyncText.get("sync.selected", receipt.selectedCount) + " · "
            + L10n.f("folderSync.result", receipt.completed.count, receipt.skipped.count,
                     receipt.selectedFailureCount, copied)
        let warnings = receipt.directoryWarningCount
        if warnings > 0 { summary += " · " + SyncText.get("sync.directoryWarnings", warnings) }
        var details: [String] = []
        var diagnostics: [String] = []
        func destination(_ path: String, _ side: FolderSyncSide?) -> String? {
            guard let route = review?.route(for: path, targetSide: side) else { return nil }
            let key = route.direction == .leftToRight ? "folderSync.toRight" : "folderSync.toLeft"
            return L10n.t(key) + " · " + route.target
        }
        for directory in receipt.unfinishedDirectories {
            let target = destination(directory.path, directory.side) ?? sideName(directory.side) + " · " + directory.path
            details.append(SyncText.get("sync.unfinishedDirectory") + "\n" + target)
        }
        for (items, key) in [(receipt.failures, "folderSync.error.failedItem"),
                             (receipt.skipped, "folderSync.error.skippedItem")] {
            for issue in items {
                let title = issue.isImplicitParent
                    ? SyncText.get("sync.parentWarning", issue.path ?? "") : L10n.f(key, issue.path ?? "")
                let explanation = [effect(issue), advice(issue.reason)].compactMap { $0 }.joined(separator: " ")
                var lines = [title]
                // 同名冲突两侧的相对路径相同，附上确认时的方向和目标，便于定位换回的文件。
                if let path = issue.path, let target = destination(path, issue.side) {
                    lines.append(target)
                } else if let side = issue.side {
                    lines.append(sideName(side))
                }
                lines.append(explanation)
                if let cleanup = issue.cleanupIssue {
                    let key = cleanup.verified ? "sync.stagingRetained" : "sync.stagingUnverified"
                    lines.append(SyncText.get(key) + "\n" + cleanup.path)
                    if let code = cleanup.code, issue.reason != .system(code) { lines.append(advice(.system(code))) }
                }
                details.append(lines.joined(separator: "\n"))
                diagnostics.append(diagnostic(issue))
            }
        }
        return Self(summary: prefix + summary, details: details.joined(separator: "\n\n"),
                    diagnostics: diagnostics.joined(separator: "\n"))
    }

    private static func sideName(_ side: FolderSyncSide) -> String {
        L10n.t(side == .left ? "folderSync.left" : "folderSync.right")
    }

    private static func location(_ issue: FolderSyncError) -> String {
        [issue.side.map(sideName), issue.path].compactMap { $0 }.joined(separator: " · ")
    }

    private static func diagnostic(_ issue: FolderSyncError) -> String {
        var fields = [location(issue), issue.localizedDescription]
        if let cleanup = issue.cleanupIssue {
            fields.append(cleanup.path)
            if let code = cleanup.code { fields.append(String(cString: strerror(code))) }
        }
        return fields.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func effect(_ issue: FolderSyncError) -> String? {
        if issue.directoryMetadataFailed { return SyncText.get("sync.metadataFailed") }
        // 无法定位原件的文案已说明交换发生过。
        if case .replacementUnverified = issue.reason { return nil }
        return switch issue.writeState {
        case .notWritten: L10n.t("folderSync.error.notWritten")
        case .rolledBack: L10n.t("folderSync.error.rolledBack")
        case .directoryCreated: L10n.t("folderSync.error.directoryCreated")
        case .replacementUnverified: L10n.t("folderSync.error.swapped")
        case .replaced: nil // 保留原件与待核对路径的说明本身已写明替换结果。
        }
    }

    static func advice(_ reason: FolderSyncError.Reason) -> String {
        switch reason {
        case .unspecified: L10n.t("folderSync.failed")
        case .nonLocalFolder, .overlappingRoots: L10n.t("folderSync.error.folders")
        case .unconfirmed, .invalidSelection: L10n.t("folderSync.error.selection")
        case .ambiguousName: L10n.t("folderSync.error.ambiguousName")
        case .changed: L10n.t("folderSync.error.changed")
        case .invalidDirection: L10n.t("folderSync.error.direction")
        case .replacementDenied: L10n.t("folderSync.error.replacement")
        case .targetChanged(let original): L10n.f("folderSync.error.targetChanged", original)
        case .originalRetained(let original): L10n.f("folderSync.error.originalRetained", original)
        case .replacementUnverified(let candidate): L10n.f("folderSync.error.unverified", candidate)
        case .system(let code):
            switch code {
            case EACCES, EPERM: L10n.t("folderSync.error.permissions")
            case EROFS: L10n.t("folderSync.error.readOnly")
            case ENOSPC, EDQUOT: L10n.t("folderSync.error.space")
            case ENOENT, ENOTDIR, ENODEV, ENXIO, ESTALE: L10n.t("folderSync.error.missing")
            case ELOOP: L10n.t("folderSync.error.link")
            case EEXIST: L10n.t("folderSync.error.changed")
            case EAGAIN, EINTR, EBUSY, ETIMEDOUT: L10n.t("folderSync.error.retry")
            default: L10n.f("folderSync.error.system", Int(code))
            }
        }
    }
}
