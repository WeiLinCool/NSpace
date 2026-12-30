import Foundation
import CoreServices
import NSpaceContracts

// 私有关注点：FSEventStream 生命周期 + C 回调 trampoline。
// 全部可变状态由 lock 串行化，故对外以 @unchecked Sendable 呈现（锁保证数据竞争自由）。

final class WatchPump: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private let continuation: AsyncStream<Void>.Continuation
    // 专用队列承接 FSEvents 回调，绝不占用主线程（后台零功耗律）。
    private let queue = DispatchQueue(label: "com.nspace.directorywatch", qos: .utility)

    private var stream: FSEventStreamRef?
    private var running = false
    private var stopped = false
    private(set) var startupError: DirectoryWatchError?

    init(path: URL, continuation: AsyncStream<Void>.Continuation) {
        // FSEvents 回报 realpath 规范路径（/var→/private/var 等）。
        // 注意 Foundation 的 resolvingSymlinksInPath 会刻意剥掉 /private 前缀，
        // 与 FSEvents 口径相反——必须用 POSIX realpath 对齐，否则过滤误杀全部真信号
        if let rp = realpath(path.path, nil) {
            self.path = String(cString: rp)
            free(rp)
        } else {
            self.path = path.path
        }
        self.continuation = continuation
    }

    /// 回调线程调用：仅当事件命中"目录自身或直接子项"时投递信号。
    /// FSEvents(FileEvents) 对 watch 路径是递归上报——深层子树的变化与"该目录列表"无关，
    /// 不过滤会把后台构建等子树噪声放大成 0.3s 一次的整目录重载（空闲 CPU 25%+ 的元凶）。
    func emit(paths: [String], rescan: Bool) {
        lock.lock(); let active = running && !stopped; lock.unlock()
        guard active else { return }
        let normalizedRoot = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let relevant = rescan || paths.contains { p in
            let np = p.hasSuffix("/") ? String(p.dropLast()) : p
            return np == normalizedRoot
                || (np as NSString).deletingLastPathComponent == normalizedRoot
        }
        guard relevant else { return }
        continuation.yield(())
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard stream == nil, !stopped else { return }

        // 已入队的回调可能迟于 stop 到达。流持有回调上下文，DirectoryWatcher.stop/deinit 拆流。
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<WatchPump>.fromOpaque(info).retain()
                return info
            }, release: { info in
                if let info { Unmanaged<WatchPump>.fromOpaque(info).release() }
            }, copyDescription: nil)

        let flags = UInt32(kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot   // 当前目录或任一祖先被移走
            | kFSEventStreamCreateFlagNoDefer)   // NoDefer: 首个变化即刻上报，其后才按 latency 合并

        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault, watchCallback, &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3, flags) else {
            startupError = DirectoryWatchError(.transient, "FSEventStream 创建失败：\(path)")
            continuation.finish()
            return
        }

        FSEventStreamSetDispatchQueue(s, queue)
        if FSEventStreamStart(s) {
            stream = s
            running = true
        } else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            startupError = DirectoryWatchError(.transient, "FSEventStream 启动失败：\(path)")
            continuation.finish()
        }
    }

    func suspend() {
        lock.lock(); defer { lock.unlock() }
        guard let s = stream, running, !stopped else { return }
        FSEventStreamStop(s)
        running = false
    }

    func resume() {
        lock.lock(); defer { lock.unlock() }
        guard let s = stream, !running, !stopped else { return }
        if FSEventStreamStart(s) { running = true }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if let s = stream {
            if running { FSEventStreamStop(s) }
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
            running = false
        }
        continuation.finish()
    }
}

// 根路径变化、丢事件要求整目录重读，不受普通子项的路径过滤限制。
private func watchCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    // 未用 UseCFTypes：eventPaths 是 char** 数组
    let raw = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
    var paths: [String] = []
    var rescan = false
    let mask = UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs)
    paths.reserveCapacity(numEvents)
    for i in 0..<numEvents {
        if eventFlags[i] & mask != 0 { rescan = true; break }
        if let cstr = raw[i] { paths.append(String(cString: cstr)) }
    }
    Unmanaged<WatchPump>.fromOpaque(info).takeUnretainedValue().emit(paths: paths, rescan: rescan)
}
