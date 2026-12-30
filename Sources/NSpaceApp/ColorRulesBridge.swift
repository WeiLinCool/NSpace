import AppKit
import ColorRulesEngine
import NSpaceContracts

/// App 层仅缓存只读投影。启动预热可提前调用 start()，首次展示也会自动异步加载。
@MainActor
final class ColorRulesBridge {
    static let shared = ColorRulesBridge()
    static let didChange = Notification.Name("nspaceColorRulesChanged")

    /// 启动时一次性取色名，滚动复用时只访问内存（含辅助功能标签）。
    let colorNames = Dictionary(uniqueKeysWithValues: FileColor.allCases.map { ($0, $0.title) })
    private lazy var store = ColorRulesStore(directory: AppDelegate.supportDirectory)
    private(set) var snapshot: ColorRuleSet?
    private(set) var loadError: ColorRulesError?

    private init() {
        Task { await reload() }
    }

    static func start() { _ = shared }

    func reload() async {
        do {
            snapshot = try await store.load()
            loadError = nil
        } catch {
            loadError = error
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func send(_ command: ColorRulesCommand) async throws(ColorRulesError) {
        snapshot = try await store.apply(command)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

extension FileColor {
    var systemColor: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .indigo: .systemIndigo
        case .purple: .systemPurple
        case .pink: .systemPink
        }
    }

    var title: String { L10n.t("accent." + rawValue) }
}

/// 在原有图标的留白中绘制色标，不改名称的三级墨色、选中底、Finder 图标或编辑框。
/// 绘制时解析动态色，外侧发丝描边把同色的选中背景与色标分开。
@MainActor
final class FileColorMark: NSView {
    var color: FileColor = .blue {
        didSet {
            needsDisplay = true
            setAccessibilityLabel(ColorRulesBridge.shared.colorNames[color])
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = min(rect.width, rect.height) / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        color.systemColor.setFill()
        path.fill()
        NSColor.controlBackgroundColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    /// 无命中时不创建额外视图；复用已着色的格子时也必须清除旧色。
    static func apply(_ item: FileItem?, to host: NSView, grid: Bool = false,
                      rules: ColorRuleSet? = ColorRulesBridge.shared.snapshot) {
        let existing = host.subviews.first { $0 is FileColorMark } as? FileColorMark
        guard let item, let color = rules?.color(for: item) else {
            existing?.isHidden = true
            return
        }
        let mark = existing ?? FileColorMark()
        if existing == nil {
            mark.translatesAutoresizingMaskIntoConstraints = false
            mark.setAccessibilityElement(true)
            mark.setAccessibilityRole(.image)
            host.addSubview(mark, positioned: .below, relativeTo: nil)
            NSLayoutConstraint.activate([
                mark.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: grid ? 4 : 0),
                grid ? mark.topAnchor.constraint(equalTo: host.topAnchor, constant: 8)
                     : mark.centerYAnchor.constraint(equalTo: host.centerYAnchor),
                mark.widthAnchor.constraint(equalToConstant: grid ? 8 : 4),
                mark.heightAnchor.constraint(equalToConstant: grid ? 8 : 16),
            ])
        }
        if existing == nil || mark.color != color { mark.color = color }
        mark.isHidden = false
    }

    /// 只更新色标，不触碰选中、标签、缩略图或编辑器。缺失项也要清除旧色。
    static func refresh(in table: NSTableView, rules: ColorRuleSet?, itemAt: @escaping (Int) -> FileItem?) {
        let column = table.column(withIdentifier: .init("name"))
        guard column >= 0 else { return }
        table.enumerateAvailableRowViews { row, index in
            guard let cell = row.view(atColumn: column) as? NameCellView else { return }
            apply(itemAt(index), to: cell, rules: rules)
        }
    }
}
