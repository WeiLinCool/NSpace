import Foundation
import SessionStore
import Synchronization

/// 同一条队列提交防抖快照和需要立即落盘的快照。不能让之前排队的 save
/// 在工作区 UUID 已写入后再覆盖它，也不能在主线程等待依赖主线程的任务。
@MainActor
final class WorkspaceSessionPersistence {
    private let store: SessionStore
    private var pending: Task<Void, Never>?

    init(store: SessionStore) { self.store = store }

    func save(_ snapshot: SessionSnapshot) {
        guard !snapshot.windows.isEmpty else { return }
        pending = Task.detached { [pending, store] in
            await pending?.value
            await store.save(snapshot)
        }
    }

    /// 新增跨重启的引用前，保证它指向的标签已经在磁盘上。SessionStore.flush
    /// 遇到写入失败会留待下次重试，因此这里需读回确认。
    func checkpoint(_ snapshot: SessionSnapshot, referencing ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return true }
        let counts = snapshot.workspaceIDCounts
        guard ids.allSatisfy({ counts[$0] == 1 }) else { return false }
        return flush(snapshot, verify: true)
    }

    @discardableResult
    func flush(_ snapshot: SessionSnapshot, verify: Bool = false) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let success = Mutex(false)
        pending = Task.detached { [pending, store] in
            await pending?.value
            if !snapshot.windows.isEmpty { await store.save(snapshot) }
            await store.flush()
            let written = verify ? await store.load() == snapshot : true
            success.withLock { $0 = written }
            done.signal()
        }
        return done.wait(timeout: .now() + 1) == .success && success.withLock { $0 }
    }
}
