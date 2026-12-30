import Darwin
import Foundation

enum Execution {
    static func run(_ preview: FolderSyncPreview, selections: [String: FolderSyncDirection],
                    confirmed: Bool, replaceExisting: Bool, progress: (FolderSyncProgress) -> Void)
    throws -> FolderSyncReceipt {
        guard confirmed else { throw FolderSyncError(.logic, "尚未确认同步", reason: .unconfirmed) }
        // 只处理引擎自己生成的条目。任何未知键（含 ../ 和绝对路径）在首次写入前整批拒绝。
        let selected = preview.entries.filter { selections[$0.relativePath] != nil }
        guard selected.count == selections.count else {
            throw FolderSyncError(.logic, "选择不属于当前比较结果", reason: .invalidSelection)
        }
        let rows = selected.filter { selections[$0.relativePath] != .skip }
        let left = try FileTree(preview.left, snapshot: preview.snapshot.left)
        let right = try FileTree(preview.right, snapshot: preview.snapshot.right)
        try validateRoots(left, right)

        var created: [NewDirectory] = []
        var links = LinkUpdates()
        var completed: [String] = [], failures: [FolderSyncError] = [], skipped: [FolderSyncError] = []
        var copied: Int64 = 0, processed: Int64 = 0
        let total = rows.reduce(Int64(0)) { sum, row in
            let direction = selections[row.id] ?? .skip
            guard row.canSync(direction), replaceExisting || row.difference != .different else { return sum }
            return sum + ((direction == .leftToRight ? row.left : row.right)?.size ?? 0)
        }
        func report(_ path: String, verifyingReplacement: Bool = false) {
            progress(FolderSyncProgress(phase: .executing, relativePath: path,
                                        completed: completed.count + failures.count + skipped.count,
                                        total: rows.count, bytesCompleted: processed, bytesTotal: total,
                                        verifyingReplacement: verifyingReplacement))
        }
        for row in rows {
            if Task.isCancelled { break }
            let path = row.relativePath
            let direction = selections[path] ?? .skip
            report(path)
            if Task.isCancelled { break }
            if row.ambiguousName {
                skipped.append(FolderSyncError(.external, "文件名无法唯一识别", path: path, reason: .ambiguousName))
            } else if !row.canSync(direction) {
                skipped.append(FolderSyncError(.external, "方向无效、内容相同或类型不支持", path: path,
                                               reason: .invalidDirection))
            } else if row.difference == .different && !replaceExisting {
                skipped.append(FolderSyncError(.external, "未授权替换已有文件", path: path, reason: .replacementDenied))
            } else {
                let source = direction == .leftToRight ? left : right
                let target = direction == .leftToRight ? right : left
                do {
                    let bytes = try sync(
                        path, from: source, to: target, created: &created, links: &links,
                        didExchange: { report(path, verifyingReplacement: true) }
                    ) { delta in
                        processed += delta
                        report(path)
                    }
                    completed.append(path)
                    copied += bytes
                } catch is CancellationError {
                    break
                } catch var error as FolderSyncError {
                    error.side = target === right ? .right : .left
                    // 替换已完成但原件未能清理：保留异常行，同时如实累计已写入量。
                    if error.writeState == .replaced { copied += source.records[path]?.info.st_size ?? 0 }
                    // 新建父目录失败时保留父目录自身的相对路径，避免把文件行说成已创建的目录。
                    failures.append(error.writeState == .directoryCreated ? error : error.at(path))
                }
            }
            report(path)
        }

        // 未完成子项的父目录保留创建时的私有权限，避免取消后只读目录挡住下次同步。
        let processedRows = completed.count + failures.count + skipped.count
        var unfinished = Set<String>()
        for row in rows.dropFirst(processedRows) {
            if unfinished.count == created.count { break }
            let bytes = row.relativePath.utf8
            for slash in bytes.indices where bytes[slash] == 47 {
                let path = String(decoding: bytes[..<slash], as: UTF8.self)
                if left.createdDirectories[path] != nil || right.createdDirectories[path] != nil {
                    unfinished.insert(path)
                }
            }
        }
        // 最后由深至浅恢复新目录权限和时间。属性失败的目录不能同时计作完成。
        var notices: [FolderSyncDirectoryNotice] = []
        for directory in created.reversed() {
            let side: FolderSyncSide = directory.target === right ? .right : .left
            if unfinished.contains(directory.path) {
                notices.append(FolderSyncDirectoryNotice(path: directory.path, side: side))
                continue
            }
            do { try directory.restoreMetadata() }
            catch let error as FolderSyncError {
                unfinished.insert(directory.path)
                var issue = error.directoryMetadataError(at: directory.path)
                issue.side = side
                issue.isImplicitParent = selections[directory.path] == nil || selections[directory.path] == .skip
                failures.append(issue)
            }
        }
        completed.removeAll { unfinished.contains($0) }
        // 最后一项已提交且核验成功时，即使此刻收到取消，也没有未执行的项。
        let interrupted = processedRows < rows.count || failures.contains { $0.cleanupIssue != nil }
        return FolderSyncReceipt(completed: completed, skipped: skipped, failures: failures,
                                 cancelled: Task.isCancelled && interrupted, bytesCopied: copied,
                                 selectedCount: rows.count, unfinishedDirectories: notices)
    }

    private static func sync(_ path: String, from source: FileTree, to target: FileTree,
                             created: inout [NewDirectory], links: inout LinkUpdates,
                             didExchange: () -> Void, advance: (Int64) -> Void) throws -> Int64 {
        // 在 UTF-8 字节上切分，文件名起始的组合字符不能吞掉分隔符。
        let parts = path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
        guard let name = parts.last, let record = source.records[path] else { throw FolderSyncError.changed(path) }
        let expected = links.current(record)
        let parent = parts.dropLast().joined(separator: "/")
        let sourceParent = try source.directory(parent)
        guard expected.matches(try sourceParent.lookup(name)) else { throw FolderSyncError.changed(path) }
        let file = expected.kind == .file ? try sourceParent.file(name, expecting: expected) : nil

        var prefix = ""
        for component in parts.prefix(file == nil ? parts.count : parts.count - 1) {
            let subpath = prefix.isEmpty ? component : prefix + "/" + component
            if target.records[subpath] == nil {
                let original = try source.directory(subpath)
                guard let directory = source.records[subpath], directory.kind == .directory,
                      directory.matches(try original.record(subpath)) else {
                    throw FolderSyncError.changed(subpath)
                }
                let container = try target.directory(prefix)
                try Task.checkCancellation()
                let new: Record
                do {
                    new = try container.createDirectory(component, from: original, expected: directory,
                                                        parentPath: (target.path as NSString).appendingPathComponent(prefix))
                } catch let error as FolderSyncError where error.writeState == .directoryCreated {
                    throw error.at(subpath)
                }
                guard new.id.device == target.rootID.device else {
                    throw FolderSyncError.changed(subpath, writeState: .directoryCreated)
                }
                target.records[subpath] = new
                target.createdDirectories[subpath] = DirectoryStamp(new)
                created.append(NewDirectory(path: subpath, source: source, target: target))
            }
            prefix = subpath
        }
        guard let file else { return 0 }
        let destination = try target.directory(parent)
        let previous = target.records[path].map(links.current)
        try destination.check(name, against: previous)
        let remaining = try destination.publish(name, replacing: previous, source: expected,
                                                target: target, parent: parent, didExchange: didExchange) { staged in
            let hash = try file.digest(path, expected: expected, copyTo: staged, advance: advance)
            guard hash == expected.digest else { throw FolderSyncError.changed(path) }
            if let previous {
                // 覆盖前复读已有文件，即使长度、修改时间都相同也不能误覆盖。
                let old = try destination.file(name, expecting: previous)
                guard try old.digest(path, expected: previous) == previous.digest else {
                    throw FolderSyncError.changed(path)
                }
            }
            // 暂存文件也可能被并发改写。回读验证，再设置属性、复查两个端点并提交。
            guard lseek(staged.fd, 0, SEEK_SET) == 0 else { throw FolderSyncError.system(path) }
            let written = try staged.record(path)
            guard written.info.st_nlink == 1, written.info.st_size == expected.info.st_size,
                  try staged.digest(path, expected: written) == hash else {
                throw FolderSyncError.changed(path)
            }
            try staged.copyMetadata(from: file, record: expected, path: path)
            guard fsync(staged.fd) == 0 else { throw FolderSyncError.system(path) }
            guard expected.matches(try source.directory(parent).lookup(name)) else {
                throw FolderSyncError.changed(path)
            }
            _ = try target.directory(parent)
        }
        if let previous, let remaining { links.noteRemoval(previous, remaining) }
        return expected.info.st_size
    }
}

private struct NewDirectory {
    let path: String
    let source: FileTree
    let target: FileTree

    func restoreMetadata() throws {
        let original = try source.directory(path)
        guard let expected = source.records[path], expected.matches(try original.record(path)) else {
            throw FolderSyncError.changed(path)
        }
        let destination = try target.directory(path)
        guard let stamp = destination.createdDirectory?.expected,
              stamp.matches(try destination.record(path)) else { throw FolderSyncError.changed(path) }
        try destination.copyMetadata(from: original, record: expected, path: path)
    }
}

/// 同一批次可在两棵树、两个方向引用同一 inode。只为原预览中完全匹配的别名
/// 提供清理瞬间的快照；不从以后某一行的现状倒推，以免接受其间的外部编辑。
private struct LinkUpdates {
    private var updates: [FileID: (initial: Record, remaining: Record)] = [:]

    func current(_ record: Record) -> Record {
        guard let entry = updates[record.id], entry.initial.matches(record),
              entry.initial.digest == record.digest else { return record }
        return entry.remaining
    }

    mutating func noteRemoval(_ before: Record, _ after: Record) {
        let initial = updates[before.id]?.initial ?? before
        updates[before.id] = (initial, after)
    }
}
