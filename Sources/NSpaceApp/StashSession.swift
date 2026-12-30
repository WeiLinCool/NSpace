import Foundation
import StashStore

/// 所有窗口共享同一写入者。主线程按用户操作顺序排队，避免同一轮的
/// 追加、清空、再追加被独立 Task 乱序投递给 actor。关窗不取消已提交的命令。
@MainActor
final class StashSession {
    static let application = StashSession(store: StashStore(directory: AppDelegate.supportDirectory))

    let store: StashStore
    private var pending: Task<Void, Never>?

    init(store: StashStore) {
        self.store = store
    }

    func submit<Value: Sendable>(_ command: @escaping @Sendable (StashStore) async throws -> Value,
                                 completion: @escaping @MainActor (Result<Value, Error>) -> Void) {
        pending = Task.detached { [pending, store] in
            await pending?.value
            let result: Result<Value, Error>
            do { result = .success(try await command(store)) }
            catch { result = .failure(error) }
            Task { @MainActor in completion(result) }
        }
    }

    /// 退出时只等待写入，不等待主线程上的 UI 回调。
    @discardableResult
    func flush() -> Bool {
        guard let pending else { return true }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await pending.value
            done.signal()
        }
        return done.wait(timeout: .now() + 1) == .success
    }
}
