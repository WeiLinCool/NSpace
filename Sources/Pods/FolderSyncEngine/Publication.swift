import Darwin
import Foundation

/// 只有本批新建的目录需要恢复属性。子项增删也会改动父目录的 ctime 和 mtime，
/// 因此只在引擎自己的单次目录写操作前后推进基线。基线失效后不可重新认领。
final class DirectoryStamp {
    var expected: Record?

    init(_ record: Record) { expected = record }
}

extension Handle {
    func changeNames(_ operation: () -> Int32) -> Int32 {
        guard let stamp = createdDirectory, let before = stamp.expected else { return operation() }
        if !before.matches(try? record("")) { stamp.expected = nil }
        let result = operation()
        let code = errno
        if result >= 0, stamp.expected != nil {
            let after = try? record("")
            // 自身的增删不应改变权限、属主和标志。
            if let after, after.id == before.id, after.info.st_mode == before.info.st_mode,
               after.info.st_uid == before.info.st_uid, after.info.st_gid == before.info.st_gid,
               after.info.st_flags == before.info.st_flags {
                stamp.expected = after
            } else {
                stamp.expected = nil
            }
        }
        errno = code
        return result
    }

    func check(_ name: String, against previous: Record?) throws {
        let actual = try lookup(name)
        guard previous?.matches(actual) ?? (actual == nil) else { throw FolderSyncError.changed(name) }
    }

    /// 在公开目录名出现前记住新目录身份。即便随后同名项被换走，也不会接管其他目录。
    func createDirectory(_ name: String, from source: Handle, expected: Record,
                         parentPath: @autoclosure () -> String) throws -> Record {
        try check(name, against: nil)
        var stage = Staging()
        guard changeNames({ mkdirat(fd, stage.name, 0o700) }) == 0 else { throw FolderSyncError.system(name) }
        let created: Record
        do {
            guard let initial = try lookup(stage.name), initial.kind == .directory else {
                throw FolderSyncError.changed(name)
            }
            let bound = try stage.bind(initial, in: self)
            let temporary = stage.name
            // COPYFILE_XATTR 会清除目标独有的属性，只能在目录公开前执行。
            let dir = try Handle(openat(fd, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), path: name)
            guard bound.matches(try dir.record(name)) else { throw FolderSyncError.changed(name) }
            try dir.copyAttributes(from: source, flags: copyfile_flags_t(COPYFILE_XATTR), path: name)
            created = try dir.record(name)
            guard expected.matches(try source.record(name)), created.matches(try lookup(temporary)) else {
                throw FolderSyncError.changed(name)
            }
            try Task.checkCancellation()
            let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_EXCL)
            guard changeNames({ renameatx_np(fd, temporary, fd, name, flags) }) == 0 else {
                throw FolderSyncError.system(name)
            }
        } catch {
            throw stage.cleanup(after: error, in: self, fallback: parentPath())
        }
        do {
            guard let published = try lookup(name), created.matches(published, afterRename: true) else {
                throw FolderSyncError.changed(name)
            }
            return published
        } catch let error as FolderSyncError {
            throw error.at(name, writeState: .directoryCreated)
        }
    }

    private func copyAttributes(from source: Handle, flags: copyfile_flags_t, path: String) throws {
        if fcopyfile(source.fd, fd, nil, flags) != 0 && errno != ENOTSUP {
            throw FolderSyncError.system(path)
        }
    }

    func copyMetadata(from source: Handle, record: Record, path: String) throws {
        // 目录扩展属性已在发布前复制。只读权限与 ACL 留到所有子项完成后再设置。
        let flags = record.kind == .directory ? COPYFILE_ACL : COPYFILE_ACL | COPYFILE_XATTR
        try copyAttributes(from: source, flags: copyfile_flags_t(flags), path: path)
        let info = record.info
        let times = [info.st_atimespec, info.st_mtimespec]
        guard fchmod(fd, info.st_mode & 0o777) == 0, futimens(fd, times) == 0 else {
            throw FolderSyncError.system(path)
        }
        // 并非所有卷都支持设置创建时间。只在源提供该属性时尝试。
        var birth = info.st_birthtimespec
        if birth.tv_sec > 0 {
            var attrs = attrlist()
            attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrs.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
            _ = fsetattrlist(fd, &attrs, &birth, MemoryLayout<timespec>.size, 0)
        }
    }

    /// 新增必须排他发布。替换时把旧目标原子交换到暂存名，重验被换下的对象才允许清理。
    /// 文件系统不支持交换时宁可报错，不降级为先删除或无条件 rename。
    func publish(_ name: String, replacing previous: Record?, source: Record, target: FileTree, parent: String,
                 didExchange: () -> Void, prepare: (Handle) throws -> Void) throws -> Record? {
        var stage = Staging()
        let staged = try Handle(changeNames {
            openat(fd, stage.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }, path: stage.name)
        var ready: Record
        do {
            let created = try staged.record(stage.name)
            try stage.bind(created, in: self, replacing: previous)
            try prepare(staged)
            ready = try staged.record(stage.name)
            ready.digest = source.digest
            guard ready.id == created.id, ready.info.st_nlink == 1, ready.matches(try lookup(stage.name)) else {
                throw FolderSyncError.changed(stage.name)
            }
            try check(name, against: previous)
            try Task.checkCancellation()
            let flags = UInt32(RENAME_NOFOLLOW_ANY | (previous == nil ? RENAME_EXCL : RENAME_SWAP))
            guard changeNames({ renameatx_np(fd, stage.name, fd, name, flags) }) == 0 else {
                throw FolderSyncError.system(name)
            }
        } catch {
            let fallback = (target.path as NSString).appendingPathComponent(parent)
            throw stage.cleanup(after: error, in: self, fallback: fallback, file: staged)
        }
        // 交换以后暂存名可能是用户原件，绝不能进入上面的清理分支。
        guard let previous else { return nil }
        return try finishReplacement(name, temporary: stage.name, previous: previous, ready: ready,
                                     target: target, parent: parent, didExchange: didExchange)
    }

    /// 使用交换后的完整记录校验身份，用交换前的摘要核对实际内容。
    private func verifyExchange(_ name: String, current: Record, expected: Record) throws -> Handle {
        guard let digest = expected.digest else { throw FolderSyncError.changed(name) }
        let opened = try file(name, expecting: current)
        guard try opened.digest(name, expected: current, afterExchange: true) == digest else {
            throw FolderSyncError.changed(name)
        }
        return opened
    }

    /// 交换后发现异常不能按暂存名再交换一次：系统不支持以 inode 为条件的换名，
    /// 再交换可能将第三方文件发布到正式路径。保留双方并给出原件位置或待核查位置。
    @discardableResult
    func finishReplacement(_ name: String, temporary: String, previous: Record, ready: Record,
                           target: FileTree, parent: String, didExchange: () -> Void = {}) throws -> Record? {
        // 先固定两侧交换后的 ctime，避免长时间回读一侧时漏掉另一侧的属性变更。
        // 回读完再从原根打开父目录，不能在已被移走的目录中清理原件。
        let newItem = try? lookup(name), oldItem = try? lookup(temporary)
        didExchange()
        guard let published = newItem, ready.matches(published, afterRename: true),
              let retained = oldItem, previous.matches(retained, afterRename: true),
              (try? verifyExchange(name, current: published, expected: ready)) != nil,
              let original = try? verifyExchange(temporary, current: retained, expected: previous),
              (try? target.directory(parent)) != nil,
              published.matches(try? lookup(name)), retained.matches(try? lookup(temporary)) else {
            throw replacementProblem(name, temporary: temporary, previous: previous, verified: false,
                                     root: target.path, parent: parent)
        }
        guard unlinkat(fd, temporary, 0) == 0 else {
            throw replacementProblem(name, temporary: temporary, previous: previous,
                                     verified: published.matches(try? lookup(name)),
                                     root: target.path, parent: parent)
        }
        // 硬链接的其余名字仍指向此描述符。仅接受刚刚由本次清理产生的一次减链。
        guard previous.info.st_nlink > 1, var remaining = try? original.record(temporary) else { return nil }
        var reduced = retained.info
        reduced.st_nlink -= 1
        guard Record(info: reduced).matches(remaining, afterRename: true) else { return nil }
        remaining.digest = previous.digest
        return remaining
    }

    /// 仅错误路径需要恢复地址。目录可能已被移动，优先从持有的目录描述符定位，
    /// 并确认暂存名仍指向原件。定位失败时，原计划路径只能作为核查线索。
    private func replacementProblem(_ name: String, temporary: String, previous: Record, verified: Bool,
                                    root: String, parent: String) -> FolderSyncError {
        let current = currentPath
        let directory = current ?? (root as NSString).appendingPathComponent(parent)
        let path = (directory as NSString).appendingPathComponent(temporary)
        guard current != nil, (try? lookup(temporary))?.id == previous.id else {
            return FolderSyncError(.external, "替换后无法确认原件位置，请核对 \(path)", path: name,
                                   reason: .replacementUnverified(candidate: path),
                                   writeState: verified ? .replaced : .replacementUnverified)
        }
        if verified {
            return FolderSyncError(.external, "文件已替换，原项保留在 \(path)", path: name,
                                   reason: .originalRetained(original: path), writeState: .replaced)
        }
        return FolderSyncError(.external, "目标发生变化，原项保留在 \(path)，请核对", path: name,
                               reason: .targetChanged(original: path), writeState: .replacementUnverified)
    }
}
