import Foundation
import FolderSyncEngine

/// 勾选只表达意愿。同名文件必须另选方向，不能从修改时间或活动窗格推断要覆盖哪一份。
struct FolderSyncSelection {
    private(set) var directions: [String: FolderSyncDirection] = [:]
    private(set) var pending: Set<String> = []

    var count: Int { directions.count + pending.count }
    var canReview: Bool { pending.isEmpty && !directions.isEmpty }

    func isChecked(_ entry: FolderSyncEntry) -> Bool {
        directions[entry.id] != nil || pending.contains(entry.id)
    }

    mutating func check(_ entry: FolderSyncEntry, _ checked: Bool) {
        if !checked {
            directions[entry.id] = nil
            pending.remove(entry.id)
        } else if !isChecked(entry) {
            switch entry.difference {
            case .leftOnly: choose(.leftToRight, for: entry)
            case .rightOnly: choose(.rightToLeft, for: entry)
            case .different: pending.insert(entry.id)
            case .identical, .typeConflict, .unsupported: break
            }
        }
    }

    mutating func choose(_ direction: FolderSyncDirection, for entry: FolderSyncEntry) {
        guard direction != .skip, entry.canSync(direction) else { return }
        pending.remove(entry.id)
        directions[entry.id] = direction
    }

    /// 确认页只展示将要提交的行。无选择、方向未决、条目已失效时都不能生成提交快照。
    func review(in preview: FolderSyncPreview) -> Review? {
        guard canReview else { return nil }
        let rows = preview.entries.filter { entry in
            guard let direction = directions[entry.id] else { return false }
            return entry.canSync(direction)
        }
        guard rows.count == directions.count else { return nil }
        return Review(preview: preview, rows: rows, directions: directions,
                      toRight: directions.values.count { $0 == .leftToRight },
                      replacements: rows.count { $0.difference == .different })
    }

    struct Review {
        let preview: FolderSyncPreview
        let rows: [FolderSyncEntry]
        let directions: [String: FolderSyncDirection]
        let toRight: Int
        let replacements: Int

        /// 双向同步不能给整个目录标注一个角色，按各行的核对结果显示来源与目标。
        var singleDirection: FolderSyncDirection? {
            if toRight == 0 { return .rightToLeft }
            return toRight == rows.count ? .leftToRight : nil
        }

        func route(for path: String, targetSide: FolderSyncSide? = nil)
            -> (direction: FolderSyncDirection, source: String, target: String)? {
            // 未勾选的父目录没有独立方向，必须由引擎报告实际写入的一侧。
            let explicit = targetSide.map { $0 == .right ? FolderSyncDirection.leftToRight : .rightToLeft }
            guard let direction = explicit ?? directions[path], direction != .skip else { return nil }
            let left = (preview.left.path as NSString).appendingPathComponent(path)
            let right = (preview.right.path as NSString).appendingPathComponent(path)
            return direction == .leftToRight ? (direction, left, right) : (direction, right, left)
        }

        func canExecute(allowReplacement: Bool) -> Bool {
            replacements == 0 || allowReplacement
        }
    }
}
