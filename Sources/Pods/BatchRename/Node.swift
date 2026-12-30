import Foundation
import NSpaceContracts

/// 两阶段临时中转支持互换、链式重命名。失败时只回滚仍属于本批的对象。
public struct BatchRenameNode: OperationNode {
    struct EntryIdentity: Hashable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let kind: mode_t
        let generation: UInt32
        let birthSeconds: Int
        let birthNanoseconds: Int

        func validate(at url: URL) throws {
            guard BatchRenameNode.entryIdentity(url) == self else { throw BatchRenameError.sourceChanged(url) }
        }
    }

    private struct Move {
        let source: URL
        let temp: URL
        let destination: URL
        let identity: EntryIdentity
    }

    public init() {}

    static func entryIdentity(_ url: URL) -> EntryIdentity? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        // lstat 绑定链接本身。出生时间与代次补充 inode 复用，不用重命名时会改变的 ctime。
        return EntryIdentity(dev: st.st_dev, ino: st.st_ino, kind: st.st_mode & S_IFMT,
                             generation: st.st_gen, birthSeconds: st.st_birthtimespec.tv_sec,
                             birthNanoseconds: st.st_birthtimespec.tv_nsec)
    }

    public func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        guard spec.kind == .batchRename else {
            throw BatchRenameError(.logic, "BatchRenameNode 仅支持 batchRename")
        }
        guard let pairs = spec.renamePairs, !pairs.isEmpty else {
            throw BatchRenameError(.logic, "batchRename 需要至少一条重命名配对")
        }

        let started = Date()
        let fm = FileManager.default
        let activePairs = pairs.filter { $0.source.lastPathComponent != $0.newName }
        if activePairs.isEmpty {
            try spec.validateSources()
            return OperationReceipt(
                id: context.operationID,
                filesDone: 0,
                bytesDone: 0,
                duration: Date().timeIntervalSince(started),
                createdURLs: pairs.map(\.source)
            )
        }

        // 1. 预检全部源、非法名、批内重名与外部碰撞
        let entries = try activePairs.map { pair in
            guard let eid = Self.entryIdentity(pair.source) else {
                throw BatchRenameError.sourceChanged(pair.source)
            }
            try spec.validateSource?(pair.source)
            if let issue = BatchRenamePlanner.nameIssue(pair.newName, parent: pair.source.deletingLastPathComponent()) {
                throw BatchRenameError(.logic, issue, path: pair.source.path)
            }
            return (pair, eid)
        }

        let sourceIDs = Set(entries.map { $0.1 })
        var seenTargets: Set<String> = []
        var plans: [Move] = []
        let batchToken = UUID().uuidString.prefix(8)

        for (index, (pair, identity)) in entries.enumerated() {
            let parent = pair.source.deletingLastPathComponent()
            let dst = parent.appendingPathComponent(pair.newName)
            let collisionKey = "\(parent.path)/\(pair.newName.lowercased())"
            if !seenTargets.insert(collisionKey).inserted {
                throw BatchRenameError(.external, "批次内存在重名目标: \(pair.newName)", path: dst.path)
            }
            if let dstID = Self.entryIdentity(dst), !sourceIDs.contains(dstID) {
                throw BatchRenameError(.external, "已存在同名项: \(pair.newName)", path: dst.path)
            }
            let hopName = ".nspace-batch-\(batchToken)-\(index)-\(UUID().uuidString.prefix(6))"
            let hop = parent.appendingPathComponent(hopName)
            plans.append(Move(source: pair.source, temp: hop, destination: dst, identity: identity))
        }

        context.report(.scanTotals(files: plans.count, bytes: 0))
        // 排队和扫描均可能过期。第一笔写入前复核整个选择，不能边改名边发现后面的项已变。
        try spec.validateSources()

        // 2. 第一阶段：全部源移入同级隐藏临时位，规避互换/链式循环碰撞
        var staged: [Move] = []
        do {
            for item in plans {
                try Task.checkCancellation()
                try item.identity.validate(at: item.source)
                try fm.moveItem(at: item.source, to: item.temp)
                staged.append(item)
            }
        } catch {
            for done in staged.reversed() where Self.entryIdentity(done.temp) == done.identity {
                try? fm.moveItem(at: done.temp, to: done.source)
            }
            if error is CancellationError || error is BatchRenameError { throw error }
            throw BatchRenameError(.external, "批量重命名暂存失败: \(error.localizedDescription)")
        }

        // 3. 第二阶段：临时位落位至最终目标名
        var landed: [Move] = []
        do {
            for (idx, item) in staged.enumerated() {
                try item.identity.validate(at: item.temp)
                try fm.moveItem(at: item.temp, to: item.destination)
                landed.append(item)
                context.report(.progress(filesDone: idx + 1, bytesDone: 0, currentPath: item.destination.path))
            }
            for item in landed { try item.identity.validate(at: item.destination) }
        } catch {
            // 已落位退回临时位 -> 全部临时位退回原始 URL
            for done in landed.reversed() where Self.entryIdentity(done.destination) == done.identity {
                try? fm.moveItem(at: done.destination, to: done.temp)
            }
            for item in staged.reversed() where Self.entryIdentity(item.temp) == item.identity {
                try? fm.moveItem(at: item.temp, to: item.source)
            }
            if error is BatchRenameError { throw error }
            throw BatchRenameError(.external, "批量重命名失败: \(error.localizedDescription)")
        }

        let created = landed.map(\.destination)
        let renamedItems = landed.map { RenamedItem(original: $0.source, renamed: $0.destination) }
        return OperationReceipt(
            id: context.operationID,
            filesDone: landed.count,
            bytesDone: 0,
            duration: Date().timeIntervalSince(started),
            createdURLs: created,
            renamedItems: renamedItems
        )
    }
}
