import Foundation
import NSpaceContracts
import Darwin

// 私有关注点：物理传输引擎 —— copyfile(3) 字节级进度 + 协作式取消 + 同卷 rename 快路径

/// 协作式取消旗标：withTaskCancellationHandler 置位，copyfile 回调轮询（跨线程安全）
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// 进度聚合器：copyfile 回调在 I/O 线程触发，加锁聚合并节流上报（≥512KB 或文件边界才发）
final class ProgressAggregator: @unchecked Sendable {
    private let lock = NSLock()
    private var filesDone = 0
    private var bytesCompleted: Int64 = 0     // 已完成文件的字节
    private var lastReported: Int64 = 0
    private let report: @Sendable (NodeEvent) -> Void

    init(completed: ScanTotals, report: @escaping @Sendable (NodeEvent) -> Void) {
        filesDone = completed.files
        bytesCompleted = completed.bytes
        lastReported = completed.bytes
        self.report = report
    }

    func currentFile(bytes: Int64, path: String) {
        lock.lock()
        let total = bytesCompleted + bytes
        let shouldReport = total - lastReported >= 512 * 1024
        if shouldReport { lastReported = total }
        let files = filesDone
        lock.unlock()
        if shouldReport { report(.progress(filesDone: files, bytesDone: total, currentPath: path)) }
    }

    /// copyfile 按文件上报，同卷 move 快路径按整棵树上报。
    func addCompleted(files: Int, bytes: Int64, path: String) {
        lock.lock()
        filesDone += files
        bytesCompleted += bytes
        lastReported = bytesCompleted
        let f = filesDone, total = bytesCompleted
        lock.unlock()
        report(.progress(filesDone: f, bytesDone: total, currentPath: path))
    }

    func snapshot() -> ScanTotals {
        lock.lock()
        defer { lock.unlock() }
        return ScanTotals(files: filesDone, bytes: bytesCompleted)
    }
}

/// 专用 I/O 队列：copyfile 阻塞调用不占用 Swift 并发协作线程池
private let ioQueue = DispatchQueue(label: "com.nspace.transfer.io", qos: .userInitiated)

extension TransferNode {
    func transferEntry(_ entry: TransferPlan.Entry, mode: TransferPlan.Mode,
                       flag: CancelFlag, progress: ProgressAggregator,
                       validateSource: (@Sendable (URL) throws -> Void)?) async throws {
        if flag.isSet { throw CancellationError() }
        try validateSource?(entry.source)
        try entry.validate()
        try checkContainment(entry)
        if entry.existing?.isDirectory == true, entry.targetTree == nil {
            throw TransferError(.external, "无法确认原目标目录内容", path: entry.destination.path)
        }

        if mode == .move, !entry.merge, entry.original.id.device == entry.parent.device {
            // 同卷直接原子换名，保留原对象身份（包括撤销时恢复原名）。
            try publish(entry.source, expected: entry.original, entry: entry, flag: flag)
            progress.addCompleted(files: entry.totals.files, bytes: entry.totals.bytes,
                                  path: entry.destination.path)
            return
        }

        // 在目标卷的独立目录中准备整个顶层项。失败/取消只清自己的半成品。
        let fm = FileManager.default
        let sourceTree = mode == .move && entry.original.isDirectory ? try TransferTree(entry.source) : nil
        let stage = entry.destination.deletingLastPathComponent()
            .appendingPathComponent(".nspace-transfer-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(stage.path, 0o700) == 0, let stageID = try TransferStamp.read(stage)?.id else {
            throw TransferError(.external, "无法创建传输暂存目录", path: stage.path)
        }
        let payload = stage.appendingPathComponent("payload")
        var preparing = true
        defer {
            if (try? TransferStamp.read(stage)?.id) == stageID {
                // 交换后 payload 可能是未经确认的旧目标。此时只允许删除空的暂存目录。
                if preparing { try? fm.removeItem(at: stage) }
                else { _ = rmdir(stage.path) }
            }
        }
        if entry.merge {
            // 在副本上做并集，避免取消或某一子项复制失败留下半个合并目录。
            try fm.copyItem(at: entry.destination, to: payload)
        }
        try await copyRecursive(from: entry.source, to: payload, reporting: entry.destination,
                                merge: entry.merge, flag: flag, progress: progress)
        guard let ready = try TransferStamp.read(payload) else {
            throw TransferError(.external, "暂存项已变化", path: payload.path)
        }
        try validateSource?(entry.source)
        try sourceTree?.validate(at: entry.source)
        try publish(payload, expected: ready, entry: entry, flag: flag) { preparing = false }

        if mode == .move {
            try sourceTree?.validate(at: entry.source)
            guard try TransferStamp.read(entry.source) == entry.original,
                  ready.matchesAfterRename(try TransferStamp.read(entry.destination)) else {
                throw TransferError(.external, "传输后对象已变化，已保留源", path: entry.source.path)
            }
            try fm.removeItem(at: entry.source)
        }
    }

    /// 新增排他发布；替换只交换面板确认过的旧对象。卷不支持时安全报错，不退回先删再写。
    private func publish(_ from: URL, expected: TransferStamp, entry: TransferPlan.Entry, flag: CancelFlag,
                         didPublish: () -> Void = {}) throws {
        try entry.targetTree?.validate(at: entry.destination)
        guard try TransferStamp.read(from) == expected else {
            throw TransferError(.external, "待传输项已变化", path: from.path)
        }
        try entry.validate()
        if flag.isSet { throw CancellationError() }
        let flags = UInt32(entry.existing == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renamex_np(from.path, entry.destination.path, flags) == 0 else {
            let reason = String(cString: strerror(errno))
            throw TransferError(.external, "无法写入 \(entry.destination.lastPathComponent): \(reason)",
                                path: entry.destination.path)
        }
        didPublish()
        guard expected.matchesAfterRename(try TransferStamp.read(entry.destination)) else {
            throw TransferError(.external, "落点已变化，请检查 \(entry.destination.path) 和 \(from.path)")
        }
        if let existing = entry.existing {
            try entry.targetTree?.validate(at: from)
            guard existing.matchesAfterRename(try TransferStamp.read(from)) else {
                throw TransferError(.external, "替换对象已变化，原件保留在 \(from.path)", path: from.path)
            }
            try FileManager.default.removeItem(at: from)
        }
    }

    private func checkContainment(_ entry: TransferPlan.Entry) throws {
        // 目录不能递归复制到自己下面，也不能用子项替换其祖先目录。
        let fm = FileManager.default
        var relationship = FileManager.URLRelationship.other
        if entry.original.isDirectory {
            try fm.getRelationship(&relationship, ofDirectoryAt: entry.source,
                                   toItemAt: entry.destination.deletingLastPathComponent().resolvingSymlinksInPath())
            guard relationship == .other else {
                throw TransferError(.logic, "不能传输到自身目录内", path: entry.source.path)
            }
        }
        if entry.existing?.isDirectory == true {
            try fm.getRelationship(&relationship, ofDirectoryAt: entry.destination,
                                   toItemAt: entry.source.deletingLastPathComponent().resolvingSymlinksInPath())
            guard relationship == .other else {
                throw TransferError(.logic, "不能替换源的父目录", path: entry.destination.path)
            }
        }
    }

    private func copyRecursive(from src: URL, to dst: URL, reporting final: URL, merge: Bool,
                               flag: CancelFlag, progress: ProgressAggregator) async throws {
        if flag.isSet { throw CancellationError() }
        let fm = FileManager.default
        guard let source = try TransferStamp.read(src) else {
            throw TransferError(.external, "源不存在: \(src.lastPathComponent)", path: src.path)
        }
        // 只有暂存的合并副本允许覆盖同名子文件；绝不跟随链接写穿到目录外。
        let existing = try TransferStamp.read(dst)
        let combine = merge && source.isDirectory && existing?.isDirectory == true
        if merge, existing != nil, !combine { try fm.removeItem(at: dst) }
        if source.isDirectory {
            if !combine { try fm.createDirectory(at: dst, withIntermediateDirectories: false) }
            let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)
            for child in children {
                try await copyRecursive(from: child, to: dst.appendingPathComponent(child.lastPathComponent),
                                        reporting: final.appendingPathComponent(child.lastPathComponent),
                                        merge: merge, flag: flag, progress: progress)
            }
        } else {
            try await copyOneFile(from: src, to: dst, reporting: final, flag: flag, progress: progress)
        }
    }

    /// 单文件 copyfile：字节级进度回调 + COPYFILE_QUIT 取消 + 半成品清理
    private func copyOneFile(from src: URL, to dst: URL, reporting final: URL,
                             flag: CancelFlag, progress: ProgressAggregator) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            ioQueue.async {
                do {
                    try copyOneFileSync(from: src, to: dst, reporting: final, flag: flag, progress: progress)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

/// copyfile 回调上下文盒（经 STATUS_CTX 透传进 C 回调）
private final class CopyContext {
    let flag: CancelFlag
    let progress: ProgressAggregator
    let dstPath: String
    init(flag: CancelFlag, progress: ProgressAggregator, dstPath: String) {
        self.flag = flag; self.progress = progress; self.dstPath = dstPath
    }
}

private func copyOneFileSync(from src: URL, to dst: URL, reporting final: URL,
                             flag: CancelFlag, progress: ProgressAggregator) throws {
    if flag.isSet { throw CancellationError() }
    let state = copyfile_state_alloc()
    defer { copyfile_state_free(state) }

    let box = CopyContext(flag: flag, progress: progress, dstPath: final.path)
    let ctx = Unmanaged.passRetained(box)
    defer { ctx.release() }

    let callback: copyfile_callback_t = { what, stage, state, _, _, ctxPtr in
        guard let ctxPtr else { return Int32(COPYFILE_CONTINUE) }
        let box = Unmanaged<CopyContext>.fromOpaque(ctxPtr).takeUnretainedValue()
        if box.flag.isSet { return Int32(COPYFILE_QUIT) }
        if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            box.progress.currentFile(bytes: Int64(copied), path: box.dstPath)
        }
        return Int32(COPYFILE_CONTINUE)
    }

    copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), ctx.toOpaque())
    copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                       unsafeBitCast(callback, to: UnsafeRawPointer.self))

    // COPYFILE_CLONE：同卷 APFS 瞬时克隆；跨卷自动退化为真实拷贝
    let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
    let rc = copyfile(src.path, dst.path, state, flags)

    if rc < 0 {
        let savedErrno = errno
        if flag.isSet || savedErrno == ECANCELED { throw CancellationError() }
        let msg = String(cString: strerror(savedErrno))
        throw TransferError(.external, "复制失败: \(msg)", path: src.path)
    }

    var size: off_t = 0
    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &size)
    if size == 0 {
        // APFS 克隆路径不搬字节（COPIED=0）：按目标实际大小入账，进度语义=逻辑传输量
        let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path)
        size = off_t((attrs?[.size] as? Int64) ?? 0)
    }
    progress.addCompleted(files: 1, bytes: Int64(size), path: final.path)
}
