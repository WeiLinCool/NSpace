import Darwin
import Foundation
import NSpaceContracts

/// 不复用 URL 缓存，尤其不能把悬空链接当成空位。目录本身的身份不随子项增删变化。
struct TransferStamp: Equatable {
    struct Timestamp: Hashable {
        let seconds: Int
        let nanoseconds: Int
        init(_ time: timespec) {
            seconds = time.tv_sec
            nanoseconds = time.tv_nsec
        }
    }
    struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        let birth: Timestamp
    }
    let id: Identity
    let modified: Timestamp
    let changed: Timestamp
    let size: Int64
    let mode: mode_t
    var isDirectory: Bool { mode & S_IFMT == S_IFDIR }

    static func read(_ url: URL, follow: Bool = false) throws -> Self? {
        var info = stat()
        guard (follow ? stat(url.path, &info) : lstat(url.path, &info)) == 0 else {
            if errno == ENOENT { return nil }
            throw TransferError(.external, "无法检查: \(url.lastPathComponent)", path: url.path)
        }
        return Self(id: Identity(device: info.st_dev, inode: info.st_ino, birth: Timestamp(info.st_birthtimespec)),
                    modified: Timestamp(info.st_mtimespec), changed: Timestamp(info.st_ctimespec),
                    size: info.st_size, mode: info.st_mode)
    }

    static func occupied(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// 换名会更新 ctime，落盘后仍要确认对象、大小、修改时间与类型。
    func matchesAfterRename(_ other: Self?) -> Bool {
        guard let other else { return false }
        return id == other.id && size == other.size && mode == other.mode && modified == other.modified
    }
}

/// 子文件原地改写不改变父目录时间。仅为可能整树移除的目录保留子项快照。
struct TransferTree {
    private var children: [String: TransferStamp] = [:]

    init(_ root: URL) throws {
        try capture(root, prefix: "")
    }

    private mutating func capture(_ directory: URL, prefix: String) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            try Task.checkCancellation()
            let child = directory.appendingPathComponent(name, isDirectory: false)
            guard let stamp = try TransferStamp.read(child) else {
                throw TransferError(.external, "目录内容已变化: \(child.path)", path: child.path)
            }
            children[prefix + name] = stamp
            if stamp.isDirectory { try capture(child, prefix: prefix + name + "/") }
        }
    }

    func validate(at directory: URL) throws {
        for (path, stamp) in children {
            let child = directory.appendingPathComponent(path, isDirectory: false)
            guard try TransferStamp.read(child) == stamp else {
                throw TransferError(.external, "目录内容已变化: \(child.path)", path: child.path)
            }
        }
    }
}

struct ScanTotals { var files = 0; var bytes: Int64 = 0 }

struct TransferPlan {
    enum Mode { case copy, move }
    struct Entry {
        let source: URL
        let original: TransferStamp
        let parent: TransferStamp.Identity
        let totals: ScanTotals
        var destination: URL
        /// 面板看到的对象。改名后清空，执行时只允许排他创建。
        var existing: TransferStamp?
        var targetTree: TransferTree?
        var merge = false

        func validate() throws {
            guard try TransferStamp.read(source) == original else {
                throw TransferError(.external, "源已变化: \(source.lastPathComponent)", path: source.path)
            }
            guard try TransferStamp.read(destination.deletingLastPathComponent(), follow: true)?.id == parent,
                  try TransferStamp.read(destination) == existing else {
                throw TransferError(.external, "目标已变化: \(destination.lastPathComponent)", path: destination.path)
            }
        }
    }
    let mode: Mode
    var entries: [Entry] = []
    var totals = ScanTotals()
    var skippedSources: [URL] = []
    var failures: [OperationFailure] = []
}

func transferFailure(_ error: any Error, source: URL) -> OperationFailure {
    let classified = error as? any ClassifiedError
    return OperationFailure(url: source, errorClass: classified?.errorClass ?? .external,
                            message: classified?.localizedDescription ?? error.localizedDescription)
}

private func validName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
}

/// 直接累加到本次操作的计划，预扫被取消时也能保留此前已确认的失败。
func makePlan(_ spec: OperationSpec, plan: inout TransferPlan) throws {
    guard [.copy, .move, .duplicate].contains(spec.kind), !spec.sources.isEmpty else {
        throw TransferError(.logic, "无效的传输请求")
    }
    // 单项撤销可一步搬回原名，不经过一个可能被别人占用的中间路径。
    let requestedName = spec.kind == .move ? spec.newName : nil
    if let requestedName, spec.sources.count != 1 || !validName(requestedName) {
        throw TransferError(.logic, "移动改名需要单一源和有效文件名")
    }
    for src in spec.sources {
        try Task.checkCancellation()
        guard let dir = spec.kind == .duplicate ? src.deletingLastPathComponent() : spec.destination else {
            throw TransferError(.logic, "copy/move 需要目标目录")
        }
        do {
            try spec.validateSource?(src)
            guard let original = try TransferStamp.read(src),
                  let parent = try TransferStamp.read(dir, follow: true), parent.isDirectory else {
                throw TransferError(.external, "源或目标目录不存在: \(src.lastPathComponent)", path: src.path)
            }
            let name = spec.kind == .duplicate
                ? keepBothName(for: src, in: dir, existsCheck: TransferStamp.occupied)
                : requestedName ?? src.lastPathComponent
            let destination = dir.appendingPathComponent(name)
            let totals = try preScan(src, original: original)
            let existing = spec.kind == .duplicate ? nil : try TransferStamp.read(destination)
            // 无法读取旧树时仍允许跳过/另存，但不能执行整树替换。
            let tree = existing?.isDirectory == true && existing?.id != original.id
                ? try? TransferTree(destination) : nil
            plan.entries.append(.init(source: src, original: original, parent: parent.id, totals: totals,
                                      destination: destination, existing: existing, targetTree: tree))
            plan.totals.files += totals.files
            plan.totals.bytes += totals.bytes
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plan.failures.append(transferFailure(error, source: src))
        }
    }
}

/// 目录深走；保留每源小计供同卷移动记账。单个不可用源不阻断其余项。
private func preScan(_ src: URL, original: TransferStamp) throws -> ScanTotals {
    guard original.isDirectory else { return ScanTotals(files: 1, bytes: original.size) }
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
    var sub = ScanTotals()
    if let walker = FileManager.default.enumerator(at: src, includingPropertiesForKeys: Array(keys)) {
        for case let child as URL in walker {
            try Task.checkCancellation()
            let rv = try? child.resourceValues(forKeys: keys)
            if rv?.isDirectory != true {
                sub.files += 1
                sub.bytes += Int64(rv?.fileSize ?? 0)
            }
        }
    }
    return sub
}

/// 按面板原始冲突集合消费裁决。等待期间目标消失不会取消跳过，新出现的目标也没有替换授权。
func resolveConflicts(plan: inout TransferPlan, context: NodeContext) async throws {
    try Task.checkCancellation()
    var asked = Set<URL>()
    let conflicts = plan.entries.compactMap { entry -> FileConflict? in
        guard let existing = entry.existing, asked.insert(entry.source).inserted else { return nil }
        return FileConflict(source: entry.source, existing: entry.destination,
                            bothDirectories: entry.original.isDirectory && existing.isDirectory)
    }
    var decisions: [URL: ConflictDecision] = [:]
    if !conflicts.isEmpty {
        guard let response = await context.resolveConflicts(conflicts) else { throw CancellationError() }
        decisions = response
    }
    try Task.checkCancellation()

    // 同一批内的第二次 replace/merge 也不能覆盖第一项刚交付的对象。
    var claimed = Set<String>()
    let sourceIDs = Set(plan.entries.map(\.original.id))
    var result: [TransferPlan.Entry] = []
    for var entry in plan.entries {
        let dir = entry.destination.deletingLastPathComponent()
        let taken: (URL) -> Bool = { url in
            TransferStamp.occupied(url) || claimed.contains(url.standardizedFileURL.path)
        }
        var rename: String?
        if let existing = entry.existing {
            switch decisions[entry.source] ?? .skip {
            case .skip:
                plan.skippedSources.append(entry.source)
                continue
            case .rename(let name) where validName(name):
                let component = dir.appendingPathComponent(name)
                rename = uniqueName(base: component.deletingPathExtension().lastPathComponent,
                                    ext: component.pathExtension, in: dir, existsCheck: taken)
            case .rename, .keepBoth:
                rename = keepBothName(for: entry.source, in: dir, existsCheck: taken)
            case .replace, .mergeFolders:
                // 父目录别名、大小写变体和硬链接同样不能删除源本体。
                if sourceIDs.contains(existing.id) {
                    rename = keepBothName(for: entry.source, in: dir, existsCheck: taken)
                } else if case .mergeFolders = decisions[entry.source] {
                    guard entry.original.isDirectory, existing.isDirectory else {
                        plan.failures.append(.init(url: entry.source, errorClass: .external,
                                                   message: "只有目录可以合并: \(entry.source.lastPathComponent)"))
                        continue
                    }
                    entry.merge = true
                }
            }
        }
        if rename == nil, claimed.contains(entry.destination.standardizedFileURL.path) {
            rename = keepBothName(for: entry.destination, in: dir, existsCheck: taken)
        }
        if let rename {
            entry.destination = dir.appendingPathComponent(rename)
            entry.existing = nil
            entry.targetTree = nil
            entry.merge = false
        }
        claimed.insert(entry.destination.standardizedFileURL.path)
        result.append(entry)
    }
    plan.entries = result
}
