import AppKit
import ColorRulesEngine
import NSpaceContracts

/// 复用文件窗格的图标、选择、目录投影与历史。这里刻意只注册只读命令，
/// 不挂载完整窗格的拖放、重命名或删除处理器，整理只改变 SortSpec。
@MainActor
final class DesktopBrowserController: NSViewController {
    let collection = IconGridCollectionView()
    let model: DirectoryViewModel
    let history: BrowserState
    let root: URL
    let coordinator: () -> FileOpsCoordinator?
    private let openInNSpace: (URL, URL?) -> Void
    private let openFile: (URL) -> Bool
    private let colorRules: () -> ColorRuleSet?

    private let status = StatusBarView()
    private let message = NSTextField(wrappingLabelWithString: "")
    let location = DesktopLocationLabel(labelWithString: "")
    let backButton = NSButton()
    let forwardButton = NSButton()
    let homeButton = NSButton()
    let windowButton = NSButton()
    private var displayed: [FileItem] = []
    private var displayedDirectory: DirectoryEntryID?
    private var displayedIDs: [URL: DirectoryEntryID] = [:]
    private var reveal: (url: URL, id: DirectoryEntryID)?
    private var started = false
    private(set) var stopped = false
    private var updating = false

    init(root: URL, coordinator: @escaping () -> FileOpsCoordinator?,
         openInNSpace: @escaping (URL, URL?) -> Void,
         openFile: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         colorRules: @escaping () -> ColorRuleSet? = { ColorRulesBridge.shared.snapshot }) {
        self.root = root
        self.coordinator = coordinator
        self.openInNSpace = openInNSpace
        self.openFile = openFile
        self.colorRules = colorRules
        history = BrowserState(url: root)
        model = DirectoryViewModel(directory: root, trackEntries: true)
        super.init(nibName: nil, bundle: nil)
        model.configureInitial(includeHidden: Preferences.showHiddenByDefault,
            sort: SortSpec(key: SortSpec.Key(rawValue: Preferences.defaultSortKey) ?? .name,
                           ascending: Preferences.defaultSortAscending, foldersFirst: Preferences.foldersFirst))
        model.addOnUpdate { [weak self] in self?.applySnapshot() }
        model.addOnError { [weak self] _ in self?.showMessage(DesktopText.unavailable, error: true) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let layout = NSCollectionViewFlowLayout()
        let size = (FileIconGridViewController.preferredIconSize / 4).rounded() * 4
        layout.itemSize = NSSize(width: size + 32, height: size + 40)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = .init(top: 12, left: 12, bottom: 12, right: 12)
        collection.collectionViewLayout = layout
        collection.backgroundColors = [.clear]
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.allowsEmptySelection = true
        collection.register(FileIconItem.self, forItemWithIdentifier: FileIconItem.reuseID)
        collection.dataSource = self
        collection.delegate = self
        collection.onDoubleClick = { [weak self] path in
            guard let self, let item = self.item(at: path) else { return }
            self.open([item])
        }
        collection.onReturnOpen = { [weak self] in self?.openSelected(nil) }
        collection.menuProvider = { [weak self] path in self?.contextMenu(at: path) }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = collection
        message.font = .systemFont(ofSize: 12)
        message.alignment = .center
        let header = makeHeader()
        let line = NSBox()
        line.boxType = .separator
        let surface = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 480))
        surface.material = .sidebar
        surface.blendingMode = .behindWindow
        surface.state = .followsWindowActiveState
        for subview in [header, line, scroll, status, message] {
            surface.addSubview(subview)
            subview.translatesAutoresizingMaskIntoConstraints = false
            let inset: CGFloat = subview === header ? 8 : (subview === message ? 16 : 0)
            subview.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset).isActive = true
            subview.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: surface.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),
            line.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: status.topAnchor),
            status.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        view = surface
        updateHeader()
        showMessage(DesktopText.loading)
        NotificationCenter.default.addObserver(self, selector: #selector(redraw),
            name: .nspaceColumnsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(colorRulesChanged),
            name: ColorRulesBridge.didChange, object: nil)
    }

    func setVisible(_ visible: Bool) {
        guard !stopped else { return }
        if visible {
            if started {
                model.resume()
            } else {
                started = true
                model.reload()
            }
        } else if started {
            model.suspend()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        windowButton.isEnabled = false
        NotificationCenter.default.removeObserver(self)
        if started { model.suspend() }
        model.stopWatching()
    }

    private func showMessage(_ text: String, error: Bool = false) {
        guard !stopped else { return }
        message.stringValue = text
        message.textColor = error ? .systemRed : .secondaryLabelColor
        message.isHidden = text.isEmpty
    }

    private func item(at path: IndexPath) -> FileItem? {
        guard path.section == 0, displayed.indices.contains(path.item) else { return nil }
        return displayed[path.item]
    }

    var selectedItems: [FileItem] {
        collection.selectionIndexPaths.sorted().compactMap { item(at: $0) }
    }

    func updateStatus() {
        guard !updating else { return }
        let selected = selectedItems
        status.update(itemCount: displayed.count, selectedCount: selected.count,
                      selectedBytes: selected.reduce(0) { $0 + ($1.size ?? 0) })
    }

    @objc private func redraw() {
        guard !stopped else { return }
        let paths = collection.selectionIndexPaths
        collection.reloadData()
        collection.selectionIndexPaths = paths
        updateStatus()
    }

    @objc private func colorRulesChanged() {
        guard !stopped else { return }
        let rules = colorRules()
        for path in collection.indexPathsForVisibleItems() {
            guard let cell = collection.item(at: path) as? FileIconItem else { continue }
            FileColorMark.apply(item(at: path), to: cell.view, grid: true, rules: rules)
        }
    }

    private func applySnapshot() {
        guard !stopped, !model.isLoading else { return }
        // 回到上层也要确认来源目录仍是原件。同路径的新文件不能继承选中。
        var wanted: [URL: DirectoryEntryID] = [:]
        if let reveal {
            wanted[reveal.url] = reveal.id
        } else if displayedDirectory == model.directoryID {
            for file in selectedItems { wanted[file.url] = displayedIDs[file.url] }
        }
        updating = true
        displayed = model.items
        displayedDirectory = model.directoryID
        displayedIDs = model.entryIDs
        windowButton.isEnabled = displayedDirectory != nil
        collection.reloadData()
        var paths = Set<IndexPath>()
        if !wanted.isEmpty {
            for (index, item) in displayed.enumerated() {
                guard let id = wanted[item.url], displayedIDs[item.url] == id else { continue }
                paths.insert(IndexPath(item: index, section: 0))
            }
        }
        collection.selectionIndexPaths = paths
        if reveal != nil, !paths.isEmpty { collection.scrollToItems(at: paths, scrollPosition: .nearestVerticalEdge) }
        reveal = nil
        updating = false
        updateStatus()
        showMessage(displayed.isEmpty ? L10n.t("empty.folder") : "")
    }

    var atRoot: Bool { history.current.standardizedFileURL.path == root.standardizedFileURL.path }

    private func move(to destination: URL?) {
        guard !stopped, let destination else { return }
        let old = model.directory
        reveal = old.deletingLastPathComponent().standardizedFileURL.path == destination.standardizedFileURL.path
            ? displayedDirectory.map { (old, $0) } : nil
        // 加载期间不能还对上一层目录的选中项执行命令。
        clearDisplay()
        collection.scroll(.zero)
        updateHeader()
        showMessage(DesktopText.loading)
        model.navigate(to: destination)
    }

    private func clearDisplay() {
        displayedDirectory = nil
        displayedIDs = [:]
        windowButton.isEnabled = false
        displayed.removeAll()
        collection.deselectAll(nil)
        collection.reloadData()
        updateStatus()
    }

    @objc func goBack(_ sender: Any?) { move(to: history.goBack()) }
    @objc func goForward(_ sender: Any?) { move(to: history.goForward()) }
    @objc func goUpFolder(_ sender: Any?) {
        if !atRoot { move(to: history.goUp()) }
    }
    @objc func goDownFolder(_ sender: Any?) { openSelected(sender) }
    @objc func returnToDesktop(_ sender: Any?) {
        guard !atRoot else { return }
        history.navigate(to: root)
        move(to: root)
    }
    @objc func refresh(_ sender: Any?) {
        guard !stopped else { return }
        if displayed.isEmpty { showMessage(DesktopText.loading) }
        model.reload()
    }
    @objc func toggleHiddenFiles(_ sender: Any?) {
        guard !stopped else { return }
        model.includeHidden.toggle()
    }
    @objc func showInWindow(_ sender: Any?) {
        let selection = selectedItems
        guard validateTargets(selection) else { return }
        openInNSpace(model.directory, selection.count == 1 ? selection.first?.url : nil)
    }
    @objc func closeDesktop(_ sender: Any?) { view.window?.performClose(sender) }

    @objc func openSelected(_ sender: Any?) { open(selectedItems) }

    private func open(_ items: [FileItem]) {
        guard !items.isEmpty, validateTargets(items) else { return }
        var failed = false
        for file in items {
            if file.isDirectory && !file.isPackage {
                guard access(file.url.path, R_OK | X_OK) == 0 else { failed = true; continue }
                if items.count == 1 {
                    history.navigate(to: file.url)
                    move(to: file.url)
                } else {
                    openInNSpace(file.url, nil)
                }
            } else if !openFile(file.url) {
                failed = true
            }
        }
        if failed { Toast.show(DesktopText.openFailed, in: view.window) }
    }

    var canUseDirectory: Bool { !stopped && !model.isSuspended && displayedDirectory != nil }

    /// 事件到达前也可能已经移走祖先或替换同名项目。整批核对后才允许转交主窗或打开。
    private func validateTargets(_ targets: [FileItem]) -> Bool {
        guard canUseDirectory, let displayedDirectory else { return false }
        guard DirectoryEntryID(model.directory, directory: true) == displayedDirectory,
              access(model.directory.path, R_OK | X_OK) == 0,
              targets.allSatisfy({ item in
                  guard let id = displayedIDs[item.url] else { return false }
                  return DirectoryEntryID(item.url) == id
              }) else {
            clearDisplay()
            showMessage(DesktopText.unavailable, error: true)
            model.reload()
            return false
        }
        return true
    }

    @objc func copy(_ sender: Any?) {
        let selection = selectedItems
        guard !selection.isEmpty, validateTargets(selection) else { return }
        coordinator()?.copy(selection.map(\.url))
    }
    @objc func copyPath(_ sender: Any?) { copyPath(to: .general) }
    func copyPath(to board: NSPasteboard) {
        coordinator()?.copyPaths(copyTargets, to: board)
    }
    @objc func copyNames(_ sender: Any?) { coordinator()?.copyNames(copyTargets) }
    private var copyTargets: [URL] {
        let selection = selectedItems
        guard validateTargets(selection) else { return [] }
        let urls = selection.map(\.url)
        return urls.isEmpty ? [model.directory] : urls
    }
}

extension DesktopBrowserController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        displayed.count
    }

    func collectionView(_ collectionView: NSCollectionView,
                        itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: FileIconItem.reuseID, for: indexPath)
        if let icon = cell as? FileIconItem, let file = item(at: indexPath) {
            icon.configure(icon: Formatters.fullIcon(for: file), name: file.name, dimmed: file.isHidden)
            FileColorMark.apply(file, to: icon.view, grid: true, rules: colorRules())
            icon.view.toolTip = file.name
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        updateStatus()
    }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateStatus()
    }
}
