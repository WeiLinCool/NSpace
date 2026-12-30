import AppKit
import StashStore
import Testing
@testable import NSpaceApp

/// 不启动 AppDelegate、导航或卷观察。每窗实际挂载暂存架，注入颜色和菜单出口，
/// 只给本组私有文件生成书签。两个冷启动子进程也只接收这个临时目录。
@MainActor
@Suite(.serialized)
struct StashWindowTests {
    @MainActor
    private final class Host {
        let window: NSWindow
        let shelf: StashShelfController
        var menu: NSMenu?
        var changes = 0
        private var closed = false
        lazy var view = StashShelfView(localize: { $0 }, accentColor: { .systemBlue }) { [weak self] menu, _ in
            self?.menu = menu
        }

        init(_ session: StashSession) {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 148),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            shelf = StashShelfController(session: session)
            window.contentView = view
            view.attach(shelf)
            let refresh = shelf.onChange
            shelf.onChange = { [weak self] in
                self?.changes += 1
                refresh?()
            }
            shelf.onError = { Issue.record("Stash command failed: \($0)") }
        }

        func close() {
            guard !closed else { return }
            closed = true
            shelf.stop()
            window.close()
        }

        func verify(_ records: [StashItem], names: [String]) throws {
            try #require(view.controller === shelf)
            try #require(shelf.items == records)
            let group = try #require(view.subviews.compactMap { $0 as? NSStackView }.first)
            try #require(group.isHidden == records.isEmpty)
            guard !records.isEmpty else { return }
            let button = try #require(group.arrangedSubviews.compactMap { $0 as? NSButton }.first)
            try #require(button.title == (names.count == 1 ? names[0] : String(names.count)))
            menu = nil
            try #require(button.sendAction(button.action, to: button.target))
            let rows = try #require(menu).items.filter { $0.submenu != nil }
            try #require(rows.map(\.title) == names)
            let ids = rows.compactMap { $0.submenu?.items.first?.representedObject as? UUID }
            try #require(ids == records.map(\.id))
        }

        func choose(_ item: NSMenuItem?) throws {
            let item = try #require(item)
            let target = try #require(item.target)
            try #require(target === view)
            let action = try #require(item.action)
            try #require(NSApp.sendAction(action, to: target, from: item))
        }
    }

    private static func fixture() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-stash-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for n in 1...8 { try Data().write(to: file(root, n), options: .withoutOverwriting) }
        return root
    }

    private static func file(_ root: URL, _ n: Int) -> URL { root.appending(path: "\(n).txt") }

    @discardableResult
    private static func verify(_ root: URL, _ session: StashSession, _ hosts: [Host],
                               _ order: [Int]) async throws -> [StashItem] {
        try #require(session.flush())
        let records = try JSONDecoder().decode([StashItem].self, from: Data(contentsOf: root.appending(path: "stash.json")))
        try #require(await session.store.all() == records)
        try #require(records.count == order.count)
        let files = order.map { file(root, $0) }
        let paths = records.compactMap { session.store.resolve($0)?.resolvingSymlinksInPath().path }
        try #require(paths == files.map { $0.resolvingSymlinksInPath().path })
        try #require(Set(records.map(\.id)).count == order.count)
        try await verifyViews(hosts, records, names: files.map(\.lastPathComponent))
        return records
    }

    private static func verifyViews(_ hosts: [Host], _ records: [StashItem], names: [String]) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while hosts.contains(where: { $0.changes == 0 || $0.shelf.items != records }) && .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        for host in hosts {
            try #require(host.changes > 0)
            try host.verify(records, names: names)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NSPACE_UITEST"] != nil))
    func defaultControllersShareOneWriter() {
        // 只核对主窗口默认构造路径的身份，不启动观察、不读写默认目录。
        let a = StashShelfController(), b = StashShelfController()
        #expect(a.store === b.store)
    }

    @Test func alternatingWindowsAndTwoColdStarts() async throws {
        let root = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let final = try await Self.firstLaunch(root)
        try await #require(processExitsWith: .success) { [root = root as URL] in
            try await Self.relaunch(root, append: true)
        }
        try await #require(processExitsWith: .success) { [root = root as URL] in
            try await Self.relaunch(root, append: false)
        }
        let saved = await StashStore(directory: root).all()
        #expect(Array(saved.prefix(3)) == final)
        #expect(saved.count == 4)
    }

    private static func firstLaunch(_ root: URL) async throws -> [StashItem] {
        let session = StashSession(store: StashStore(directory: root))
        let a = Host(session), b = Host(session)
        defer { a.close(); b.close() }
        let both = [a, b]
        // 两窗都已装入空架，再从 B 开始交替写。否则旧实现可能碰巧从磁盘读到 B。
        try await verifyViews(both, [], names: [])
        b.shelf.add([Self.file(root, 1), Self.file(root, 2)])
        let initial = try await Self.verify(root, session, both, [1, 2])
        for _ in 0..<10 { a.shelf.start() }
        let updates = a.changes
        a.shelf.add([Self.file(root, 3)])
        try await Self.verify(root, session, both, [1, 2, 3])
        #expect(a.changes == updates + 1)
        b.shelf.add([Self.file(root, 4), Self.file(root, 1)])
        let four = try await Self.verify(root, session, both, [1, 2, 3, 4])
        #expect(Array(four.prefix(2)) == initial)
        a.close()
        let closed = a.changes
        let c = Host(session)
        defer { c.close() }
        try await Self.verify(root, session, [b, c], [1, 2, 3, 4])
        try c.choose(c.menu?.items[2].submenu?.items.first)
        try await Self.verify(root, session, [b, c], [1, 2, 4])
        b.shelf.reorder(ids: [four[1].id, four[3].id, four[2].id, four[0].id])
        let final = try await Self.verify(root, session, [b, c], [2, 4, 1])
        #expect(a.changes == closed)
        return final
    }

    private static func relaunch(_ root: URL, append: Bool) async throws {
        let session = StashSession(store: StashStore(directory: root))
        let a = Host(session)
        defer { a.close() }
        if append {
            try await verify(root, session, [a], [2, 4, 1])
            a.shelf.add([file(root, 5)])
        }
        try await verify(root, session, [a], [2, 4, 1, 5])
    }

    @Test func queuedClearStaleIDsConcurrentAddsAndCloseDuringWrite() async throws {
        let root = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = StashSession(store: StashStore(directory: root))
        let a = Host(session), b = Host(session)
        defer { a.close(); b.close() }
        let both = [a, b]
        a.shelf.add([Self.file(root, 1)])
        let old = try await Self.verify(root, session, both, [1])
        // 不让出主线程，清空必须排在前后两批追加之间，旧删除不能移除同路径新项。
        b.shelf.add([Self.file(root, 2)])
        try a.choose(a.menu?.items.first { $0.title == "stash.clear" })
        b.shelf.add([Self.file(root, 1), Self.file(root, 3)])
        a.shelf.remove(ids: old.map(\.id))
        let current = try await Self.verify(root, session, both, [1, 3])
        #expect(current.first?.id != old.first?.id)
        let store = session.store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 1...8 {
                let file = Self.file(root, i)
                group.addTask { try await store.add([file, file]) }
            }
            try await group.waitForAll()
        }
        let concurrent = await store.all()
        let actual = concurrent.compactMap { store.resolve($0)?.deletingPathExtension().lastPathComponent }.compactMap(Int.init)
        try #require(actual.sorted() == Array(1...8))
        try await Self.verify(root, session, both, actual)
        // 旧订阅已有一帧等待主线程，停止并重启时不得让该帧再覆盖新订阅。
        let updates = a.changes
        b.shelf.remove(ids: [current[0].id])
        try #require(session.flush())
        a.shelf.stop()
        b.shelf.clearAll()
        try #require(session.flush())
        a.shelf.start()
        try await Self.verify(root, session, both, [])
        #expect(a.changes == updates + 1)
        a.shelf.add([Self.file(root, 7)])
        a.close()
        try await Self.verify(root, session, [b], [7])
        weak var released: StashShelfController?
        do {
            let temporary = Host(session)
            released = temporary.shelf
            try await Self.verify(root, session, [b, temporary], [7])
            temporary.window.close() // 没有显式 stop 也不能被观察任务保活
        }
        #expect(released == nil)
    }
}
