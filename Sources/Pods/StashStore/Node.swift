import Foundation
import NSpaceContracts

/// 暂存架权威状态唯一 Commit Owner（actor 串行提交，BG-5/BG-8 单进程定界）。
/// 存储目录构造注入（Axiom 2）：App 传 Application Support，测试传临时目录。
public actor StashStore {
    private let fileURL: URL
    private var items: [StashItem] = []
    private var loaded = false
    private var observers: [UUID: AsyncStream<[StashItem]>.Continuation] = [:]

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("stash.json")
    }

    // MARK: 查询

    public func all() -> [StashItem] {
        try? ensureLoaded()
        return items
    }

    /// 注册与首帧在同一个 actor 回合内完成。每个窗口只有这一条有序流，
    /// 忙时只保留最新完整快照，不会有独立的初始读取晚到覆盖后续提交。
    public func snapshots() -> AsyncStream<[StashItem]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[StashItem]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        observers[id] = continuation
        continuation.yield(all())
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        observers[id] = nil
    }

    /// 解析暂存目标（目标已删除返回 nil，UI 据此置灰）
    public nonisolated func resolve(_ item: StashItem) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: item.bookmarkData, options: [],
                        relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    // MARK: 变更（全部经此 actor 串行提交 + 原子落盘）

    /// 批量加入（同路径去重：已暂存的路径静默跳过）；返回实际新增项
    @discardableResult
    public func add(_ urls: [URL]) throws -> [StashItem] {
        try ensureLoaded()
        var seen = Set(items.compactMap { resolve($0)?.standardizedFileURL.path })
        var added: [StashItem] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
            let data: Data
            do {
                data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            } catch {
                throw StashError(.external, "无法暂存「\(url.lastPathComponent)」: \(error.localizedDescription)")
            }
            seen.insert(path)
            added.append(StashItem(bookmarkData: data))
        }
        guard !added.isEmpty else { return [] }
        try commit(items + added)
        return added
    }

    public func remove(ids: [UUID]) throws {
        try ensureLoaded()
        let removal = Set(ids)
        try commit(items.filter { !removal.contains($0.id) })
    }

    public func clear() throws {
        try ensureLoaded()
        try commit([])
    }

    /// 按身份重排，旧窗口未见的新项留在原位；已删除项、重复 ID 均忽略。
    public func reorder(ids: [UUID]) throws {
        try ensureLoaded()
        var remaining = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered = ids.compactMap { remaining.removeValue(forKey: $0) }.makeIterator()
        let reordered = items.map { remaining[$0.id] == nil ? (ordered.next() ?? $0) : $0 }
        try commit(reordered)
    }

    // MARK: 私有：加载与原子落盘

    private func ensureLoaded() throws {
        guard !loaded else { return }
        do {
            items = try JSONDecoder().decode([StashItem].self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            items = []
        } catch {
            // 不能把暂时不可读或损坏的档案当成新建空架覆盖。
            throw StashError(.external, "暂存架读取失败: \(error.localizedDescription)")
        }
        loaded = true
    }

    private func commit(_ next: [StashItem]) throws {
        guard next != items else { return }
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(next)
            // 原子替换成功才发布，失败时所有窗口继续显示上次已提交状态。
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw StashError(.external, "暂存架保存失败: \(error.localizedDescription)")
        }
        items = next
        for observer in observers.values { observer.yield(next) }
    }
}
