import AppKit

/// 剪切属于某次剪贴板写入。不同窗口可以拿到同名板的不同 AppKit 对象。
@MainActor
final class FileClipboard: NSObject, NSPasteboardTypeOwner {
    private static let boards = NSMapTable<NSString, FileClipboard>.strongToWeakObjects()
    private static let ownerType = NSPasteboard.PasteboardType("com.nspace.clipboard-owner")

    static func shared(for board: NSPasteboard) -> FileClipboard {
        let name = board.name.rawValue as NSString
        if let existing = boards.object(forKey: name) { return existing }
        let clipboard = FileClipboard(board)
        boards.setObject(clipboard, forKey: name)
        return clipboard
    }

    let board: NSPasteboard
    private let grids = NSHashTable<PaneGridController>.weakObjects()
    private var cut: Cut?
    var isPastingCut: Bool { cut?.pasting == true }

    private init(_ board: NSPasteboard) {
        self.board = board
        super.init()
        // 剪贴板管理器提前取走所有延迟数据后，AppKit 可能不再发易主回调。
        NotificationCenter.default.addObserver(self, selector: #selector(refreshCut),
                                                name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    func observe(_ grid: PaneGridController) { grids.add(grid) }

    private struct Cut {
        let change: Int
        let urls: [URL]
        let origins: [URL: MoveOrigin]
        var pasting = false

        func matches(_ url: URL) -> Bool {
            guard let origin = origins[url] else { return false }
            return MoveOrigin(url) == origin
        }
    }

    func isCut(_ url: URL) -> Bool {
        guard let cut, cut.matches(url.absoluteURL) else { return false }
        return cut.change == board.changeCount
    }

    func write(_ urls: [URL], cutOrigins: [URL: MoveOrigin]? = nil) -> Bool {
        let change = board.clearContents()
        guard board.writeObjects(urls as [NSURL]), board.changeCount == change else {
            clearCut()
            return false
        }
        if let cutOrigins {
            // URL 立即写入。另挂一个延迟类型以接收易主事件，不用定时器。
            // 类型本身不授权移动，剪贴板历史工具重放它也只会得到普通拷贝。
            board.addTypes([Self.ownerType], owner: self)
            guard board.changeCount == change else { clearCut(); return false }
            cut = Cut(change: change, urls: urls.map(\.absoluteURL), origins: cutOrigins)
            redraw()
        } else {
            clearCut()
        }
        return true
    }

    nonisolated func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
        sender.setData(Data(), forType: type)
    }

    nonisolated func pasteboardChangedOwner(_ sender: NSPasteboard) {
        // AppKit 可在 clearContents 内同步回调。离开写入栈后只检查当前代次。
        Task { @MainActor [weak self] in self?.refreshCut() }
    }

    @objc private func refreshCut(_ notification: Notification? = nil) {
        if let cut, board.changeCount != cut.change { clearCut() }
    }

    func writeText(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
        clearCut()
    }

    /// nil 表示读到一半发生换板，或同一次剪切正在另一个窗口执行。
    func readFiles() -> (urls: [URL], cutChange: Int?)? {
        let change = board.changeCount
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (board.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
        guard board.changeCount == change else { return nil }
        guard let cut, cut.change == change, cut.urls == urls.map(\.absoluteURL) else {
            clearCut()
            return (urls, nil)
        }
        guard !isPastingCut else { return nil }
        return (urls, change)
    }

    @discardableResult
    func beginMove() -> [URL: MoveOrigin]? {
        cut?.pasting = true
        return cut?.origins
    }

    func finishMove(change: Int, retry: Bool) {
        guard let cut, cut.change == change else { return }
        if retry, board.changeCount == change, cut.urls.allSatisfy(cut.matches) {
            self.cut?.pasting = false
        } else {
            clearCut()
        }
    }

    private func clearCut() {
        guard cut != nil else { return }
        cut = nil
        redraw()
    }

    private func redraw() {
        for grid in grids.allObjects {
            grid.visiblePanes.forEach { $0.redrawActiveList() }
        }
    }
}
