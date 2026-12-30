import Foundation

enum Comparison {
    /// 叶子句柄只知道文件名。用枚举上下文补齐侧别和完整相对路径，根错误保留绝对路径。
    private static func read<T>(_ side: FolderSyncSide, _ path: String = "", _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch var error as FolderSyncError {
            error.side = side
            throw path.isEmpty ? error : error.at(path)
        }
    }

    static func run(left: URL, right: URL,
                    progress: (FolderSyncProgress) -> Void) throws -> FolderSyncPreview {
        try Task.checkCancellation()
        let a = try read(.left) { try FileTree(left) }
        let b = try read(.right) { try FileTree(right) }
        try validateRoots(a, b)
        var entries: [FolderSyncEntry] = []
        var pending = [""]
        var bytes: Int64 = 0

        // 用相对路径工作栈，深层树不递归占用调用栈，也不累计打开的目录描述符。
        while let parent = pending.popLast() {
            try Task.checkCancellation()
            let l = try read(.left, parent) { try a.records[parent] == nil ? nil : a.directory(parent) }
            let r = try read(.right, parent) { try b.records[parent] == nil ? nil : b.directory(parent) }
            let lhs = try read(.left, parent) { try l?.names(parent) ?? [] }
            let rhs = try read(.right, parent) { try r?.names(parent) ?? [] }
            for name in lhs.union(rhs).sorted() {
                try Task.checkCancellation()
                let path = parent.isEmpty ? name : parent + "/" + name
                func report() {
                    progress(FolderSyncProgress(phase: .comparing, relativePath: path,
                                                completed: entries.count, total: 0,
                                                bytesCompleted: bytes, bytesTotal: 0))
                }
                func record(_ side: FolderSyncSide, _ dir: Handle?, _ names: Set<String>) throws -> Record? {
                    try read(side, path) {
                        let item = try dir?.lookup(name)
                        if item == nil && names.contains(name) { throw FolderSyncError.changed(path) }
                        return item
                    }
                }
                var x = try record(.left, l, lhs), y = try record(.right, r, rhs)
                // 在不区分大小写的卷上 A 与 a 可能命中同一项。只禁用歧义行，保留其余预览。
                let ambiguous = (x != nil && !lhs.contains(name)) || (y != nil && !rhs.contains(name))
                let difference: FolderSyncDifference
                let artifact = Staging.matches(name, x) || Staging.matches(name, y)
                if artifact || ambiguous || !supported(x, in: a) || !supported(y, in: b) {
                    difference = .unsupported
                } else if let x, let y, x.kind != y.kind {
                    difference = .typeConflict
                } else {
                    if (x ?? y)?.kind == .directory {
                        pending.append(path)
                    } else {
                        func advance(_ increment: Int64) {
                            bytes += increment
                            if increment >= Handle.chunkSize { report() }
                        }
                        if let record = x, let l {
                            x?.digest = try read(.left, path) {
                                try l.file(name, expecting: record).digest(path, expected: record, advance: advance)
                            }
                        }
                        if let record = y, let r {
                            y?.digest = try read(.right, path) {
                                try r.file(name, expecting: record).digest(path, expected: record, advance: advance)
                            }
                        }
                    }
                    if x == nil { difference = .rightOnly }
                    else if y == nil { difference = .leftOnly }
                    else { difference = x?.digest == y?.digest ? .identical : .different }
                }
                a.records[path] = x
                b.records[path] = y
                entries.append(FolderSyncEntry(relativePath: path, left: x?.item, right: y?.item,
                                               difference: difference, ambiguousName: ambiguous, isSyncArtifact: artifact))
                report()
            }
        }
        try Task.checkCancellation()
        entries.sort { $0.relativePath < $1.relativePath }
        return FolderSyncPreview(left: left, right: right, entries: entries,
                                 snapshot: Snapshot(left: a.records, right: b.records))
    }

    /// 不沿链接、挂载点或同名类型冲突继续下钻，绝不打开 FIFO、设备或套接字。
    private static func supported(_ record: Record?, in tree: FileTree) -> Bool {
        guard let record else { return true }
        return record.id.device == tree.rootID.device && (record.kind == .file || record.kind == .directory)
    }
}
