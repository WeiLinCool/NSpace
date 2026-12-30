import AppKit
import NSpaceKernel
import NSpaceContracts
import ArchiveEngine
import Frecency
import TrashLedger

/// 操作后显露落点（新建完成 → 选中并按需进入重命名）；列表/图标视图各自实现（分栏传 nil）
@MainActor
protocol FileRevealTarget: AnyObject {
    func prepareReveal(_ url: URL, rename: Bool, focus: Bool)
    /// 取走并清空待定位目标。切视图模式时用来「搬家」：读盘途中切走，pending 还挂在旧视图上，
    /// 不搬就永久丢失，而且会在旧视图里留成日后突然"幽灵跳选"并抢焦点的定时炸弹。
    func takePendingReveal() -> (url: URL, rename: Bool)?
}

extension FileRevealTarget {
    func prepareReveal(_ url: URL, rename: Bool) {
        prepareReveal(url, rename: rename, focus: true)
    }
}

/// UI → 内核桥（每窗口一个）：把用户意图翻译成 OperationSpec 交给 OperationKernel，
/// 由胶囊节点执行（BG-1：本层零写型文件 API）。负责剪贴板、撤销注册、操作后刷新窗格。
@MainActor
final class FileOpsCoordinator {
    let kernel: OperationKernel
    private(set) weak var grid: PaneGridController?
    /// 本窗口的撤销栈（经 MainWindowController.windowWillReturnUndoManager 接入 ⌘Z）
    let undoManager = UndoManager()

    private let clipboard: FileClipboard

    /// 「放回原处」台账内存镜像（供 validateMenuItem 同步诚实校验，避免异步 actor 竞态）
    private var knownTrashedPaths: Set<String> = []

    /// 使用习惯学习（M28）：全应用打开/进入记账的载体（AppDelegate 注入同一实例；nil=不学习）。
    var frecencyStore: FrecencyStore?

    /// 「放回原处」台账（AppDelegate 注入同一实例；nil=不记账 → 放回原处一律不可用）
    var trashLedger: TrashLedger? {
        didSet { syncKnownTrashedPathsFromLedger() }
    }

    private func syncKnownTrashedPathsFromLedger() {
        guard let led = trashLedger else { knownTrashedPaths = []; return }
        Task { @MainActor [weak self] in
            let paths = await led.allTrashedPaths()
            self?.knownTrashedPaths = paths
        }
    }

    func canPutBackAny(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, trashLedger != nil else { return false }
        return urls.contains { knownTrashedPaths.contains($0.standardizedFileURL.path) }
    }

    /// 记一次访问（打开文件/进入文件夹）——供聚焦搜索按使用习惯排序。actor 异步提交，发后不等。
    func recordAccess(_ url: URL) {
        guard let store = frecencyStore else { return }
        Task { await store.record(url) }
    }

    init(kernel: OperationKernel, grid: PaneGridController, pasteboard: NSPasteboard = .general) {
        self.kernel = kernel
        self.grid = grid
        clipboard = FileClipboard.shared(for: pasteboard)
        clipboard.observe(grid)
    }

    // MARK: 剪贴板状态查询（列表按此灰显剪切项 + 菜单诚实校验）

    func isCut(_ url: URL) -> Bool { clipboard.isCut(url) }

    static var hasClipboardFiles: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSURL.self],
                                           options: [.urlReadingFileURLsOnly: true])
    }

    static var canPasteOrCreateFromPasteboard: Bool {
        hasClipboardFiles || contentPayload(from: .general) != nil
    }

    // MARK: 复制 / 剪切 / 粘贴 / 拷贝路径

    func copy(_ urls: [URL]) {
        guard !urls.isEmpty, clipboard.write(urls) else { return }
        Toast.show(L10n.f("toast.copied", urls.count), in: grid?.viewIfLoaded?.window)
    }

    func cut(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let origins = moveOrigins(for: urls.map(\.absoluteURL))
        guard clipboard.write(urls, cutOrigins: origins) else { return }
        Toast.show(L10n.f("toast.cutN", urls.count), in: grid?.viewIfLoaded?.window)
    }

    func paste(into directory: URL, revealIn list: FileRevealTarget? = nil) {
        paste(into: directory, revealIn: list, forceMove: false)
    }

    /// ⌥⌘V「将项目移到这里」：不必先 ⌘X，直接把剪贴板里的文件移动到当前目录
    func movePaste(into directory: URL, revealIn list: FileRevealTarget? = nil) {
        paste(into: directory, revealIn: list, forceMove: true)
    }

    private func paste(into directory: URL, revealIn list: FileRevealTarget?, forceMove: Bool) {
        guard let (urls, cutChange) = clipboard.readFiles() else { return }
        guard !urls.isEmpty else {
            if forceMove {
                NSSound.beep()
                Toast.show(L10n.t("toast.pasteNothing"), in: grid?.viewIfLoaded?.window)
            } else {
                pasteContentAsNewFile(into: directory, revealIn: list)
            }
            return
        }
        let dest = directory.standardizedFileURL
        guard urls.allSatisfy({ !Self.isSelfOrDescendant(destination: dest, ofSource: $0) }) else {
            NSSound.beep()
            return
        }
        let move = forceMove || cutChange != nil
        // 首次粘贴和重试均由传输节点复验剪切时的原件，不能重新采信同名文件。
        let origins = cutChange == nil ? nil : clipboard.beginMove()
        let spec = OperationSpec(kind: move ? .move : .copy, sources: urls, destination: dest)
        let cancellationID = cutChange.map(Toast.ID.cancelledPaste)
        run(spec, origins: origins, cancellationID: cancellationID) { [weak self] receipt in
            guard let self, let receipt else { return }
            if move { self.registerMoveUndo() }
            if let first = receipt.transferredItems.first?.destination {
                list?.prepareReveal(first, rename: false)
            }
            let result = TransferFeedback(receipt: receipt, requested: urls.count)
            // 失败（含无回执失败）由进度窗统一呈现。
            let window = self.grid?.viewIfLoaded?.window
            if result.failed == 0 && (forceMove || !result.allSucceeded) {
                Toast.show(result.message(move: move), in: window, id: result.wasCancelled ? cancellationID : nil)
            } else if result.allSucceeded, let cancellationID {
                Toast.dismiss(cancellationID, in: window)
            }
        } onTerminal: { [clipboard] state, receipt in
            guard let cutChange else { return }
            // 取消和失败都可能没有回执。已交付的空目录也算落盘。
            let landed = receipt.map {
                !$0.transferredItems.isEmpty || !$0.createdURLs.isEmpty || $0.filesDone > 0 || $0.bytesDone > 0
            } ?? false
            clipboard.finishMove(change: cutChange, retry: state == .cancelled && !landed)
        }
    }

    /// 剪贴板内容 → 新文件。类型优先级：PNG → TIFF → PDF → RTF → 纯文本。
    /// 内容不在本层落盘（BG-1）：随 `newFile` Command 交给内核，由 LocalOps 写。
    /// pasteboard 可注入（自测走私有板，不碰用户真实剪贴板）。
    func pasteContentAsNewFile(into directory: URL, revealIn list: FileRevealTarget? = nil,
                               from pasteboard: NSPasteboard? = nil) {
        guard let payload = Self.contentPayload(from: pasteboard ?? clipboard.board) else {
            NSSound.beep()
            Toast.show(L10n.t("toast.pasteNothing"), in: grid?.view.window)
            return
        }
        run(OperationSpec(kind: .newFile, sources: [], destination: directory,
                          newName: payload.name, contents: payload.data)) { [weak self] receipt in
            guard let self, let url = receipt?.createdURLs.first else { return }
            // 落地后在列表里选中它。rename: false——名字是按内容类型推导的，
            // 直接弹重命名框会打断"粘完就用"的动作
            list?.prepareReveal(url, rename: false)
            Toast.show(L10n.f("toast.pastedAsFile", url.lastPathComponent),
                       in: self.grid?.view.window)
        }
    }

    /// 从剪贴板取「内容 + 建议文件名」。纯函数（pasteboard 入参），可确定性单测。
    nonisolated static func contentPayload(from pb: NSPasteboard) -> (name: String, data: Data)? {
        // 顺序即优先级：图片类先于文本，否则从浏览器复制的图片会退化成一段 HTML 文本
        let candidates: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"), (.tiff, "tiff"), (.pdf, "pdf"), (.rtf, "rtf"),
        ]
        for (type, ext) in candidates {
            if let d = pb.data(forType: type), !d.isEmpty {
                return (L10n.t("paste.imageBaseName") + "." + ext, d)
            }
        }
        if let s = pb.string(forType: .string), !s.isEmpty {
            return (L10n.t("paste.textBaseName") + ".txt", Data(s.utf8))
        }
        return nil
    }

    /// 拷贝路径。pasteboard 可注入：默认写系统剪贴板（产品行为），自测注入私有板——
    /// 既不污染用户真实剪贴板，也不会被机器上任何别的进程中途改写造成假失败（实测撞到过）。
    func copyPaths(_ urls: [URL], to pasteboard: NSPasteboard? = nil) {
        guard !urls.isEmpty else { return }
        let target = pasteboard.map { FileClipboard.shared(for: $0) } ?? clipboard
        target.writeText(urls.map(\.path).joined(separator: "\n"))
        Toast.show(urls.count == 1 ? L10n.t("toast.copiedPath")
                   : String(format: L10n.t("toast.copiedPaths"), urls.count),
                   in: grid?.view.window)
    }

    func copyNames(_ urls: [URL], to pasteboard: NSPasteboard? = nil) {
        guard !urls.isEmpty else { return }
        let target = pasteboard.map { FileClipboard.shared(for: $0) } ?? clipboard
        target.writeText(urls.map(\.lastPathComponent).joined(separator: "\n"))
        Toast.show(urls.count == 1 ? L10n.t("toast.copiedName")
                   : L10n.f("toast.copiedNames", urls.count),
                   in: grid?.view.window)
    }

    // MARK: 清空废纸篓 / 放回原处（v0.19.19）

    /// 清空废纸篓：**不可逆**。读废纸篓内容（只读，BG-1 允许）→ 确认 → 经内核 `.delete`。
    /// 围栏根 = 该废纸篓本身，节点会拒绝围栏之外的任何项。
    func emptyTrash(at trash: URL, in window: NSWindow?) {
        guard let window = window ?? grid?.view.window, window.attachedSheet == nil else { return }
        // 用 options: [] 读全量：篓里可能有点文件，按显示过滤会漏删、"清空"就成了半句真话
        let victims = (try? FileManager.default.contentsOfDirectory(
            at: trash, includingPropertiesForKeys: nil, options: [])) ?? []
        guard !victims.isEmpty else {
            Toast.show(L10n.t("toast.trashAlreadyEmpty"), in: window)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.f("alert.emptyTrash.title", victims.count)
        alert.informativeText = L10n.t("alert.emptyTrash.body")
        // 回车绝不能触发清空：不可逆操作不许一路回车就执行。
        // 实现靠**把取消放在第一按钮位**，而不是 `alert.window.defaultButtonCell = 取消.cell`
        // ——后者是绘制期旧 API，不会把 "\r" 从「清空」搬到「取消」上；App 非活动、
        // sheet 不是 key 窗口时 AppKit 那次同步根本不发生，默认键仍在「清空」上
        // （真门三轮稳定复现）。那不是断言读不到，是安全不变量当时就不成立。
        //
        // 换位后的真实键位（实测读数，不是推测）：AppKit 按**标题**认出「取消」并给它
        // Escape，这条规则压过「第一按钮拿 Return」——于是回车不绑任何按钮、Esc 取消。
        // 刻意保持这样：一个按钮只能绑一个键，而 Esc 是取消弹框的通用手势，
        // 回车在破坏性弹框里本就该无响应。
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t("alert.emptyTrash.confirm"))
        alert.buttons[1].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.performEmptyTrash(at: trash, victims: victims)
        }
    }

    /// 永久删除只从已确认的窗口动作进入。
    private func performEmptyTrash(at trash: URL, victims: [URL]) {
        guard !victims.isEmpty else { return }
        run(OperationSpec(kind: .delete, sources: victims, destination: trash)) { [weak self] receipt in
            guard let self, let receipt else { return }
            // 台账里对应条目一并作废（那些落点已经不存在了）
            for u in victims { self.knownTrashedPaths.remove(u.standardizedFileURL.path) }
            if let led = self.trashLedger { Task { await led.forget(victims) } }
            if receipt.failures.isEmpty {
                Toast.show(L10n.f("toast.trashEmptied", receipt.filesDone), in: self.grid?.view.window)
            } else {
                Toast.show(L10n.f("toast.trashEmptiedPartial", receipt.filesDone,
                                  receipt.failures.count, receipt.failures[0].message),
                           in: self.grid?.view.window)
            }
        }
    }

    /// 放回原处：只对**台账里有记录**的项有效（= NSpace 自己删掉的）。
    /// 别的应用删的项没有记录，菜单项诚实置灰——不假装能放回。
    func putBack(_ urls: [URL]) {
        guard !urls.isEmpty, let led = trashLedger else { NSSound.beep(); return }
        Task { @MainActor in
            let map = await led.origins(of: urls)
            let known = urls.compactMap { u in map[u].map { (trashed: u, original: $0) } }
            guard !known.isEmpty else {
                Toast.show(L10n.t("toast.putBackUnknown"), in: self.grid?.view.window)
                return
            }
            // 复用既有的"搬回原处 + 必要时改名回原名"链路（撤销废纸篓走的就是这条）
            self.restore(known.map { TrashedItem(original: $0.original, trashed: $0.trashed) })
            for item in known { self.knownTrashedPaths.remove(item.trashed.standardizedFileURL.path) }
            await led.forget(known.map(\.trashed))
            Toast.show(L10n.f("toast.putBackN", known.count), in: self.grid?.view.window)
        }
    }

    /// ⌥⌘⌫ 立即永久删除（经 EraserNode 围栏校验证，取消放在第一按钮防回车误删）
    func deleteImmediately(_ urls: [URL], window: NSWindow?) {
        guard !urls.isEmpty else { return }
        guard let fence = Self.commonFenceRoot(of: urls) else { NSSound.beep(); return }
        guard let host = window ?? grid?.view.window, host.attachedSheet == nil else {
            run(OperationSpec(kind: .delete, sources: urls, destination: fence))
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = urls.count == 1
            ? L10n.f("alert.deleteImmediately.single", urls[0].lastPathComponent)
            : L10n.f("alert.deleteImmediately.multi", urls.count)
        alert.informativeText = L10n.t("alert.deleteImmediately.body")
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t("alert.deleteImmediately.confirm"))
        alert.buttons[1].hasDestructiveAction = true
        alert.beginSheetModal(for: host) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            self.run(OperationSpec(kind: .delete, sources: urls, destination: fence)) { [weak self] receipt in
                guard let self, let receipt else { return }
                for src in urls { self.knownTrashedPaths.remove(src.standardizedFileURL.path) }
                if let led = self.trashLedger { Task { await led.forget(urls) } }
                if receipt.failures.isEmpty {
                    Toast.show(L10n.f("toast.deletedPermanently", receipt.filesDone),
                               in: self.grid?.view.window)
                } else {
                    Toast.show(receipt.failures[0].message, in: self.grid?.view.window)
                }
            }
        }
    }

    private nonisolated static func commonFenceRoot(of urls: [URL]) -> URL? {
        guard let firstParent = urls.first?.standardizedFileURL.deletingLastPathComponent() else { return nil }
        var components = firstParent.pathComponents
        for u in urls.dropFirst() {
            let parentComps = u.standardizedFileURL.deletingLastPathComponent().pathComponents
            let sharedCount = zip(components, parentComps).prefix { $0 == $1 }.count
            components = Array(components.prefix(sharedCount))
        }
        guard components.count > 1 else { return nil } // 拒绝退化为 "/" 围栏
        return NSURL.fileURL(withPathComponents: components)
    }

    // MARK: 内核操作

    func moveToTrash(_ urls: [URL]) {
        moveToTrash(urls, archiveOriginals: [])
    }

    private func moveToTrash(_ urls: [URL], archiveOriginals: [ArchiveSource]) {
        guard !urls.isEmpty else { return }
        // 废纸篓可浏览之后新出现的情形：对**已在 ~/.Trash 里**的项再 trash 一次。
        // 实测 `fm.trashItem` 此时是安全的空操作（返回同一路径、文件仍在、不抛错），
        // 所以不存在数据风险；但那样会弹一句"已移到废纸篓 N 项"的假话。诚实拒绝，不装。
        // 真正的出路是永久删除，那需要新的内核 kind + 新胶囊节点（不可逆操作，归用户拍）。
        // 量词是 `contains` 不是 `allSatisfy`：混选（一部分在废纸篓、一部分不在）用 allSatisfy
        // 会放行，然后吐司按 items.count 报一个虚高的数、⌘Z 也会拿到一份不自洽的撤销集。
        // 整批拒绝是可预期的行为；用户把选中收窄一次就能继续。
        if urls.contains(where: { TrashLocation.isInsideTrash($0) }) {
            Toast.show(L10n.t("toast.alreadyInTrash"), in: grid?.view.window)
            return
        }
        run(OperationSpec(kind: .trash, sources: urls,
                          validateSource: Self.archiveValidator(archiveOriginals))) { [weak self] receipt in
            guard let self, let receipt else { return }
            let items = receipt.trashedItems
            // 真落地的那部分必须能撤销，哪怕整个 run 因为别的项判了 .failed
            if !items.isEmpty {
                self.registerRestoreUndo(items)
                // 落台账：「放回原处」跨会话可用全靠它（UndoManager 只活在本窗本次会话里）
                let pairs = items.map { (original: $0.original, trashed: $0.trashed) }
                for p in pairs { self.knownTrashedPaths.insert(p.trashed.standardizedFileURL.path) }
                if let led = self.trashLedger { Task { await led.record(pairs) } }
            }
            // 旧版此路径**零反馈**（copy/move 有吐司，trash 没有），用户只看到行消失。
            // 部分失败时更要说清：几项成了、几项没成、第一条原因是什么。
            if receipt.failures.isEmpty {
                guard !items.isEmpty else { return }
                Toast.show(L10n.f("toast.trashedN", items.count), in: self.grid?.view.window)
            } else {
                Toast.show(L10n.f("toast.trashedPartial", items.count,
                                  receipt.failures.count, receipt.failures[0].message),
                           in: self.grid?.view.window)
            }
        }
    }

    func duplicate(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        run(OperationSpec(kind: .duplicate, sources: urls))
    }

    // MARK: 归档（压缩 / 解压；ArchiveEngine 胶囊，读 Preferences 归档默认值构造 ArchiveOptions）

    private struct SourceChanged: ClassifiedError, LocalizedError {
        let path: String?
        let errorClass = ErrorClass.external
        var localizedDescription: String { L10n.t("archive.sourceChanged") }
        var errorDescription: String? { localizedDescription }
    }

    /// 随命令保留最初的快照，不能在轮到执行时把替代物当作新的基准。
    private static func archiveValidator(_ originals: [ArchiveSource]) -> (@Sendable (URL) throws -> Void)? {
        guard !originals.isEmpty else { return nil }
        let expected = Dictionary(originals.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        return { url in
            guard expected[url]?.isCurrent == true else { throw SourceChanged(path: url.path) }
        }
    }

    /// 压缩选中项为一个归档包（格式取设置；多源用本地化默认基名，单源节点从名字推导）
    func compress(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let sources = urls.compactMap { ArchiveSource($0, allowDirectory: true) }
        guard sources.count == urls.count else { archiveChanged(); return }
        let keepOriginal = Preferences.archiveKeepOriginal
        let options = ArchiveOptions(format: Preferences.archiveFormat, password: nil,
                                     keepOriginal: keepOriginal)
        // 多源归档基名用本地化"归档"（节点在共同父目录下打包）；单源交由节点省扩展名命名
        let baseName = urls.count > 1 ? L10n.t("archive.defaultName") : nil
        run(OperationSpec(kind: .compress, sources: urls, newName: baseName, archiveOptions: options,
                          validateSource: Self.archiveValidator(sources))) { [weak self] receipt in
            guard let self, let receipt, receipt.failures.isEmpty, receipt.filesDone == 1,
                  receipt.createdURLs.count == 1, ArchiveSource(receipt.createdURLs[0]) != nil else { return }
            let name = receipt.createdURLs.first?.lastPathComponent ?? ""
            Toast.show(L10n.f("toast.compressed", name), in: self.grid?.view.window)
            // 保留原文件=false → 打包成功后把原文件移到废纸篓（复用 trash + 撤销路径）
            if !keepOriginal { self.moveToTrash(urls, archiveOriginals: sources) }
        }
    }

    /// 解压选中的归档（into=nil 表示解到压缩包同目录；含"解压到…"时传目标目录）
    func extract(_ urls: [URL], into directory: URL?) {
        let archives = urls.compactMap { ArchiveSource($0) }
        guard !archives.isEmpty, archives.count == urls.count, archives.allSatisfy(\.canExtract) else {
            archiveChanged()
            return
        }
        extract(archives: archives, into: directory)
    }

    func extract(archives: [ArchiveSource], into directory: URL?) {
        guard !archives.isEmpty else { return }
        if let directory, !directory.isFileURL || directory.host?.isEmpty == false || TrashLocation.isInsideTrash(directory) {
            Toast.show(L10n.t("archive.browser.destinationError"), in: grid?.viewIfLoaded?.window)
            return
        }
        let options = ArchiveOptions(password: nil, keepOriginal: true, extractInto: directory,
                                     createWrapper: Preferences.extractCreateWrapper)
        startExtraction(archives, options: options, keepArchive: Preferences.extractKeepArchive)
    }

    /// 每包独立提交。失败和取消也保留已发布的回执，不把整批重放给内核。
    struct ExtractionReport {
        struct Entry {
            let source: ArchiveSource
            let state: RunState
            let receipt: OperationReceipt?
        }
        var entries: [Entry] = []
        var failed: [Entry] { entries.filter { $0.state != .completed } }
        var retry: [ArchiveSource] {
            failed.compactMap { entry in
                guard case .failed = entry.state, entry.receipt?.createdURLs.isEmpty != false,
                      entry.source.canExtract else { return nil }
                return entry.source
            }
        }
        var outputCount: Int { entries.reduce(0) { $0 + ($1.receipt?.createdURLs.count ?? 0) } }
        var canRemoveOriginals: Bool {
            !entries.isEmpty && entries.allSatisfy { entry in
                guard entry.state == .completed, let receipt = entry.receipt,
                      receipt.failures.isEmpty, receipt.filesDone == 1, !receipt.createdURLs.isEmpty,
                      entry.source.canExtract else { return false }
                return receipt.createdURLs.allSatisfy {
                    $0.standardizedFileURL.path != entry.source.url.standardizedFileURL.path
                        && ArchiveSource($0, allowDirectory: true) != nil
                }
            }
        }
    }

    private func extractIndividually(_ archives: [ArchiveSource], options: ArchiveOptions) async -> ExtractionReport {
        var report = ExtractionReport()
        for source in archives {
            guard !Task.isCancelled else { break }
            guard source.canExtract else {
                report.entries.append(.init(source: source, state: .failed(
                    message: L10n.t("archive.browser.error.source"), errorClass: .external), receipt: nil))
                continue
            }
            let kernel = self.kernel
            let id = await kernel.submit(.init(kind: .extract, sources: [source.url], archiveOptions: options,
                                               validateSource: Self.archiveValidator([source])))
            await withTaskCancellationHandler {
                for await projection in await kernel.projections() where projection.id == id && projection.state.isTerminal {
                    let receipt = await kernel.receipt(id)
                    report.entries.append(.init(source: source, state: projection.state, receipt: receipt))
                    break
                }
            } onCancel: {
                Task { await kernel.cancel(id) }
            }
            if report.entries.last?.state == .cancelled || Task.isCancelled { break }
        }
        return report
    }

    @discardableResult
    func startExtraction(_ archives: [ArchiveSource], options: ArchiveOptions, keepArchive: Bool)
        -> Task<ExtractionReport, Never> {
        Task {
            let result = await extractIndividually(archives, options: options)
            reloadLists()
            guard !Task.isCancelled else { return result }
            let window = grid?.viewIfLoaded?.window
            if result.failed.isEmpty, result.entries.count == archives.count {
                Toast.show(L10n.f("toast.extracted", result.outputCount), in: window)
                if !keepArchive {
                    guard result.canRemoveOriginals else { archiveChanged(); return result }
                    moveToTrash(archives.map(\.url), archiveOriginals: archives)
                }
                return result
            }
            guard let window else { return result }
            let retry = result.retry
            presentExtractionFailure(result, total: archives.count, retry: retry, options: options, in: window)
            return result
        }
    }

    static func extractionAlert(_ result: ExtractionReport, total: Int, retry: [ArchiveSource]) -> NSAlert {
        let alert = NSAlert()
        let failed = result.failed
        let completed = result.entries.count - failed.count
        alert.messageText = L10n.f("archive.extractionIncomplete", completed, total - completed)
        alert.informativeText = failed.prefix(5).map { entry in
            let message: String
            if case let .failed(reason, _) = entry.state { message = reason }
            else { message = L10n.t("progress.cancelled") }
            return entry.source.url.lastPathComponent + " — " + message
        }.joined(separator: "\n")
        alert.addButton(withTitle: L10n.t("menu.closeWindow"))
        if !retry.isEmpty { alert.addButton(withTitle: L10n.t("archive.retryFailed")) }
        // 加密包可直接转入有安全输入框的所选项解压流程。
        if retry.count == 1, ArchiveEngineNode.canBrowse(retry[0].url) {
            alert.addButton(withTitle: L10n.t("menu.browseArchive"))
        }
        return alert
    }

    private func presentExtractionFailure(_ result: ExtractionReport, total: Int, retry: [ArchiveSource],
                                          options: ArchiveOptions, in window: NSWindow) {
        let alert = Self.extractionAlert(result, total: total, retry: retry)
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            if response == .alertThirdButtonReturn, let source = retry.first {
                ArchiveBrowserController.present(source: source, in: window)
            } else if response == .alertSecondButtonReturn, !retry.isEmpty {
                // 部分失败后不再自动清理任何原件，包括重试成功的那一份。
                self?.startExtraction(retry, options: options, keepArchive: true)
            }
        }
    }

    private func archiveChanged() {
        Toast.show(L10n.t("archive.sourceChanged"), in: grid?.viewIfLoaded?.window)
    }

    func newFolder(in directory: URL, revealIn list: FileRevealTarget?) {
        run(OperationSpec(kind: .newFolder, sources: [], destination: directory,
                          newName: L10n.t("newItem.folder"))) { receipt in
            if let url = receipt?.createdURLs.first { list?.prepareReveal(url, rename: true) }
        }
    }

    func newFile(in directory: URL, revealIn list: FileRevealTarget?) {
        run(OperationSpec(kind: .newFile, sources: [], destination: directory,
                          newName: L10n.t("newItem.file"))) { receipt in
            if let url = receipt?.createdURLs.first { list?.prepareReveal(url, rename: true) }
        }
    }

    /// ⌃⌘N 用所选项目新建文件夹（Finder 经典效率流）：建目录 → 移入所选 → 选中文件夹并进入重命名
    func newFolderWithSelection(_ urls: [URL], in directory: URL, revealIn list: FileRevealTarget?) {
        guard !urls.isEmpty else { return }
        // 建目录也要排队，不能等建完时才把同名替代物当成原始选区。
        let origins = moveOrigins(for: urls)
        run(OperationSpec(kind: .newFolder, sources: [], destination: directory,
                          newName: L10n.t("newItem.folder"))) { [weak self] receipt in
            guard let self, let folderURL = receipt?.createdURLs.first else { return }
            // 文件夹已创建，即便后续移动没有全部成功，仍定位这个文件夹。
            self.transfer(urls: urls, into: folderURL, move: true, origins: origins) { _ in
                list?.prepareReveal(folderURL, rename: true)
            }
        }
    }

    /// 批量重命名弹窗 + 原子提交 + ⌘Z 整批撤销
    func presentBatchRename(urls: [URL], in window: NSWindow?, revealIn list: FileRevealTarget?) {
        guard !urls.isEmpty else { return }
        BatchRenameSheetController.present(sources: urls, hostWindow: window ?? grid?.view.window) { [weak self] pairs in
            self?.executeBatchRename(pairs: pairs, revealIn: list)
        }
    }

    func executeBatchRename(pairs: [RenamePair], revealIn list: FileRevealTarget? = nil) {
        executeBatchRename(pairs: .init(pairs: pairs), revealIn: list)
    }

    /// 非编辑器入口也要在返回事件循环前固定身份。
    func rename(_ url: URL, to newName: String, completion: @escaping @MainActor (Bool) -> Void) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != url.lastPathComponent else { completion(true); return }
        guard let expected = DirectoryEntryID(url) else {
            Toast.show(L10n.t("rename.sourceChanged"), in: grid?.viewIfLoaded?.window)
            completion(false)
            return
        }
        Task { completion(await rename(url, to: trimmed, expected: expected) != nil) }
    }

    func rename(_ url: URL, to newName: String, expected: DirectoryEntryID) async -> URL? {
        guard let dst = await performRename(url, to: newName, expected: expected) else { return nil }
        registerRenameUndo(from: dst, to: url, expected: expected, history: RenameHistory())
        return dst
    }

    private struct RenameSourceChanged: ClassifiedError {
        let errorClass = ErrorClass.external
        var localizedDescription: String { L10n.t("rename.sourceChanged") }
    }

    private func performRename(_ url: URL, to name: String, expected: DirectoryEntryID) async -> URL? {
        let spec = OperationSpec(kind: .rename, sources: [url], newName: name, validateSource: { source in
            guard DirectoryEntryID(source) == expected else { throw RenameSourceChanged() }
        })
        defer { reloadLists() }
        do { try spec.validateSources() } catch {
            Toast.show(L10n.t("rename.sourceChanged"), in: grid?.viewIfLoaded?.window)
            return nil
        }
        let id = await kernel.submit(spec)
        guard await waitTerminal(id), let receipt = await kernel.receipt(id),
              receipt.filesDone == 1, receipt.createdURLs.count == 1, let dst = receipt.createdURLs.first,
              dst.path == url.deletingLastPathComponent().appendingPathComponent(name).path else {
            let key = DirectoryEntryID(url) == expected ? "rename.failed" : "rename.sourceChanged"
            Toast.show(L10n.t(key), in: grid?.viewIfLoaded?.window)
            return nil
        }
        // 不能把落地后、读取回执前换入的文件注册为新的撤销对象。
        guard DirectoryEntryID(dst) == expected else {
            Toast.show(L10n.t("rename.sourceChanged"), in: grid?.viewIfLoaded?.window)
            return nil
        }
        return dst
    }

    @MainActor private final class RenameHistory {
        var pending: Task<Bool, Never>?
    }

    private func registerRenameUndo(from src: URL, to dst: URL, expected: DirectoryEntryID, history: RenameHistory) {
        // UndoManager 仅在同步回调内把反向操作放入正确的栈。每次改名独立持有目标，
        // 快速连续撤销/重做按顺序执行，失败只清除这一条的反向操作。
        undoManager.registerUndo(withTarget: history) { [weak self, history] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.registerRenameUndo(from: dst, to: src, expected: expected, history: history)
                let previous = history.pending
                history.pending = Task {
                    guard await previous?.value != false else { return false }
                    guard await self.performRename(src, to: dst.lastPathComponent, expected: expected) != nil else {
                        self.undoManager.removeAllActions(withTarget: history)
                        return false
                    }
                    return true
                }
            }
        }
        undoManager.setActionName(L10n.t("undo.rename"))
    }

    // MARK: F5 复制 / F6 移动 到另一窗格

    func copyToOtherPane(_ urls: [URL]) { transferToOtherPane(urls, move: false) }
    func moveToOtherPane(_ urls: [URL]) { transferToOtherPane(urls, move: true) }

    private func transferToOtherPane(_ urls: [URL], move: Bool) {
        guard !urls.isEmpty else { return }
        guard let dir = otherPaneDirectory() else { NSSound.beep(); return }
        // 与拖拽/暂存架共用同一提交路径（不重复实现）
        transfer(urls: urls, into: dir, move: move)
    }

    private func otherPaneDirectory() -> URL? {
        guard let grid else { return nil }
        let panes = grid.visiblePanes
        guard panes.count > 1 else { return nil }
        let next = panes[(grid.activePaneIndex + 1) % panes.count]
        return next.activeTab.browser.current
    }

    // MARK: 拖拽投放（列表/面包屑/暂存架共用；Finder 惯例：同卷移动、跨卷复制、⌥ 强制复制）

    /// 拖拽落点提交：内部按拖放偏好 + ⌥ 判定 kind（auto=同卷移动跨卷复制；forceCopy=⌥ 强制复制）
    func dropTransfer(urls: [URL], into destination: URL, forceCopy: Bool,
                      onComplete: (@MainActor (Bool) -> Void)? = nil) {
        guard !urls.isEmpty else { onComplete?(false); return }
        let move = Self.effectiveMove(urls: urls, into: destination, optionCopy: forceCopy)
        transfer(urls: urls, into: destination, move: move, onComplete: onComplete)
    }

    /// 拖放落点"移动还是复制"的唯一判定（validateDrop 视觉反馈与 dropTransfer 实际提交共用）：
    /// - auto：Finder 惯例——⌥ 强制复制、同卷移动、跨卷复制
    /// - copy：恒复制
    /// - move：同卷恒移动、跨卷退化复制（忽略 ⌥）
    static func effectiveMove(urls: [URL], into destination: URL, optionCopy: Bool) -> Bool {
        let sameVolume = urls.allSatisfy { isSameVolume($0, destination) }
        switch Preferences.dragBehavior {
        case "copy": return false
        case "move": return sameVolume
        default:     return !optionCopy && sameVolume
        }
    }

    /// 显式复制/移动到目录（暂存架批量操作用；onComplete(true) 表示操作完成）
    func transfer(urls: [URL], into destination: URL, move: Bool,
                  origins: [URL: MoveOrigin]? = nil,
                  onComplete: (@MainActor (Bool) -> Void)? = nil) {
        guard !urls.isEmpty else { onComplete?(false); return }
        let dest = destination.standardizedFileURL
        // 防御复检：目录严禁投进它自己或子孙（UI 层 validateDrop 已挡，此处兜底）
        guard urls.allSatisfy({ !Self.isSelfOrDescendant(destination: dest, ofSource: $0) }) else {
            NSSound.beep(); onComplete?(false); return
        }
        // 全部已在目标目录：移到原处无操作；复制则走正常 copy 触发自源冲突弹面板（与粘贴语义统一，M27-B）
        if move, urls.allSatisfy({ $0.standardizedFileURL.deletingLastPathComponent().path == dest.path }) {
            onComplete?(false)
            return
        }
        let spec = OperationSpec(kind: move ? .move : .copy, sources: urls, destination: dest)
        run(spec, origins: origins) { [weak self] receipt in
            guard let self, let receipt else { onComplete?(false); return }
            let result = TransferFeedback(receipt: receipt, requested: urls.count)
            if move { self.registerMoveUndo() }
            // 进度窗会立即展示失败项、计数和恢复建议，包括有真实失败的中途取消。
            if result.failed == 0 {
                Toast.show(result.message(move: move), in: self.grid?.viewIfLoaded?.window)
            }
            // 暂存架的 true 会清空整批；不能把部分成功或全部跳过报成全部完成。
            onComplete?(result.allSucceeded)
        }
    }

    /// destination 是否为 source 自身或其子孙（拒绝把目录投进它自己）
    nonisolated static func isSelfOrDescendant(destination: URL, ofSource source: URL) -> Bool {
        let src = source.standardizedFileURL.path
        let dst = destination.standardizedFileURL.path
        return dst == src || dst.hasPrefix(src.hasSuffix("/") ? src : src + "/")
    }

    /// 同卷判断（未知按跨卷处理 → 复制，避免误移动）
    nonisolated static func isSameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let va = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let vb = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else { return false }
        return va.isEqual(vb)
    }

    // MARK: 撤销废纸篓（把 trashed 搬回 original；复用 move/rename 语义，内核零业务分支）

    private func registerRestoreUndo(_ items: [TrashedItem]) {
        undoManager.registerUndo(withTarget: self) { coord in
            MainActor.assumeIsolated { coord.restore(items) }
        }
        undoManager.setActionName(L10n.t("undo.trash"))
    }

    /// internal 而非 private：「放回原处」复用同一条搬回链路（不另写一份，
    /// 否则两处会各自漂——撤销能改名回原名、放回原处却不能，那就是同病不同修）
    func restore(_ items: [TrashedItem]) {
        // 注册重做：再次移到废纸篓（撤销/重做循环）
        undoManager.registerUndo(withTarget: self) { coord in
            MainActor.assumeIsolated { coord.moveToTrash(items.map(\.original)) }
        }
        undoManager.setActionName(L10n.t("undo.trash"))
        for item in items {
            let parent = item.original.deletingLastPathComponent()
            run(OperationSpec(kind: .move, sources: [item.trashed], destination: parent)) { [weak self] _ in
                // 回收站曾因重名改名 → 搬回后再更名回原名
                let landed = parent.appendingPathComponent(item.trashed.lastPathComponent)
                if landed.lastPathComponent != item.original.lastPathComponent {
                    self?.run(OperationSpec(kind: .rename, sources: [landed],
                                            newName: item.original.lastPathComponent))
                }
            }
        }
    }

    // MARK: 内部：提交 + 等待终态 + 刷新

    private func moveOrigins(for urls: [URL]) -> [URL: MoveOrigin] {
        urls.reduce(into: [:]) { $0[$1] = MoveOrigin($1) }
    }

    private func run(_ spec: OperationSpec, origins: [URL: MoveOrigin]? = nil,
                     cancellationID: Toast.ID? = nil,
                     onComplete: (@MainActor (OperationReceipt?) -> Void)? = nil,
                     onTerminal: (@MainActor (RunState, OperationReceipt?) -> Void)? = nil) {
        let originals = origins ?? (spec.kind == .move ? moveOrigins(for: spec.sources) : [:])
        Task { @MainActor in
            let id: UUID
            if spec.kind == .move {
                // 交给节点逐项复验，某个源在队列中被替换时不影响其余项的回执。
                id = await kernel.submit(OperationSpec(kind: .move, sources: spec.sources,
                                                        destination: spec.destination, newName: spec.newName) { url in
                    try spec.validateSource?(url)
                    guard let expected = originals[url], MoveOrigin(url) == expected else { throw MoveStep.Changed() }
                })
            } else {
                do { try spec.validateSources() } catch { archiveChanged(); return }
                id = await kernel.submit(spec)
            }
            var receipt: OperationReceipt?
            for await p in await kernel.projections() where p.id == id {
                guard p.state.isTerminal else { continue }
                // 任一终态都取回执，不只 .completed：部分失败的 run 状态是 .failed，
                // 但内核已把回执存下（里面有真落地的那部分）。只在 .completed 取回执
                // 等于把"已经做成的事"连同状态一起丢掉——撤销与汇报全没了。
                receipt = await kernel.receipt(id)
                if spec.kind == .trash, spec.validateSource != nil, receipt == nil,
                   case let .failed(message, _) = p.state {
                    Toast.show(message, in: grid?.viewIfLoaded?.window)
                }
                // 无回执的传输失败也由进度窗呈现。快速取消不会自动弹窗。
                if receipt == nil, p.state == .cancelled, spec.kind == .move || spec.kind == .copy {
                    Toast.show(L10n.t("progress.cancelled"), in: grid?.viewIfLoaded?.window, id: cancellationID)
                }
                onTerminal?(p.state, receipt)
                break
            }
            if spec.kind == .move, let receipt {
                pendingMove = receipt.transferredItems.compactMap { item in
                    originals[item.source].flatMap { MoveStep(reversing: item, original: $0) }
                }
            }
            onComplete?(receipt)
            pendingMove = []
            reloadLists()
        }
    }

    private func waitTerminal(_ id: UUID) async -> Bool {
        for await p in await kernel.projections() where p.id == id {
            switch p.state {
            case .completed: return true
            case .failed, .cancelled: return false
            default: continue
            }
        }
        return false
    }

    // 仅在 run 的同步完成回调内有效，来自本次回执中可安全还原的实际落点。
    private var pendingMove: [MoveStep] = []
    private(set) var moveReplay: Task<Void, Never>?

    private final class MoveAction {
        var steps: [MoveStep] = []
    }

    private func registerMoveUndo() {
        guard !pendingMove.isEmpty else { return }
        let action = MoveAction()
        action.steps = pendingMove
        pendingMove = []
        // 异步完成的两个独立命令即使落在同一轮事件循环，也应各占一步。
        let automatic = undoManager.groupsByEvent
        if automatic, undoManager.groupingLevel == 1 {
            // 先前命令的自动分组仍打开。保持事件结束时由系统关闭分组的约定。
            undoManager.endUndoGrouping()
            undoManager.beginUndoGrouping()
            registerMoveAction(action)
            return
        }
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        registerMoveAction(action)
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = automatic
    }

    private func registerMoveAction(_ action: MoveAction) {
        // UndoManager 弱持有 target。每次独立持有本次动作，失败时只移除它，不伤其他命令。
        undoManager.registerUndo(withTarget: action) { [weak self, action] _ in
            self?.replayMove(action)
        }
        undoManager.setActionName(L10n.t("undo.move"))
    }

    private func replayMove(_ action: MoveAction) {
        // 必须在 isUndoing/isRedoing 仍为 true 时注册反向动作。快速连续按键依次等待
        // 上一批的回执，只反转真落地的步骤，绝不在异步完成后重新压入普通撤销栈。
        let inverse = MoveAction()
        registerMoveAction(inverse)
        let previous = moveReplay
        moveReplay = Task {
            await previous?.value
            var cancelled = false
            var completed = 0
            var needsSummary = false
            for step in action.steps.reversed() {
                // 未提交内核的身份变化、占名冲突没有进度行，必须保留唯一的可见提示。
                do { try step.validate(step.from) } catch { needsSummary = true; continue }
                let spec = OperationSpec(kind: .move, sources: [step.from],
                                         destination: step.to.deletingLastPathComponent(),
                                         newName: step.to.lastPathComponent, validateSource: step.validate)
                let id = await kernel.submit(spec)
                var reportedFailure = false
                for await p in await kernel.projections() where p.id == id && p.state.isTerminal {
                    if case .failed = p.state { reportedFailure = true }
                    cancelled = p.state == .cancelled
                    break
                }
                let receipt = await kernel.receipt(id)
                if let item = receipt?.transferredItems.first, item.source == step.from {
                    completed += 1
                    if let reverse = MoveStep(reversing: item, original: step.identity) {
                        inverse.steps.append(reverse)
                    }
                } else if !reportedFailure {
                    needsSummary = true
                }
                cancelled = cancelled || receipt?.wasCancelled == true
                if cancelled { break }
            }
            if inverse.steps.isEmpty { undoManager.removeAllActions(withTarget: inverse) }
            if needsSummary {
                let prefix = cancelled ? L10n.t("progress.cancelled") + " · " : ""
                let text = TransferFeedback.text("transfer.moveIncomplete", completed, action.steps.count)
                Toast.show(prefix + text, in: grid?.viewIfLoaded?.window)
            }
            reloadLists()
        }
    }

    /// 操作后重新读取各可见窗格活动列表（真实 FS 投影刷新 + 同步卷可用容量）
    private func reloadLists() {
        grid?.visiblePanes.forEach {
            $0.reloadActiveList()
            $0.refreshVolumeSpace()
        }
    }

}
