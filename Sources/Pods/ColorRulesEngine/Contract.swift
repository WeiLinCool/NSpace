import Foundation
import NSpaceContracts

/// 只存语义色名。明暗外观、对比度及选中效果留给 AppKit。
public enum FileColor: String, Codable, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, indigo, purple, pink
}

public struct ColorRule: Codable, Equatable, Identifiable, Sendable {
    public enum Match: String, Codable, CaseIterable, Sendable {
        case extensions, nameIs, nameContains, nameBegins, nameEnds, typeIdentifier
        case file, folder, package, symlink, hidden, image, video, audio, archive, text

        public var requiresValue: Bool {
            switch self {
            case .extensions, .nameIs, .nameContains, .nameBegins, .nameEnds, .typeIdentifier: true
            default: false
            }
        }
    }

    public let id: UUID
    public let match: Match
    public let value: String
    public let color: FileColor
    public let isEnabled: Bool

    public init(id: UUID = UUID(), match: Match, value: String = "",
                color: FileColor, isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.value = match.requiresValue ? value : ""
        self.color = color
        self.isEnabled = isEnabled
    }

    /// 编辑器和提交共用校验。名称匹配整个文件名（含扩展名），扩展名可用逗号分隔。
    public var isValid: Bool { CompiledRule(self) != nil }
}

public enum ColorRulesCommand: Sendable {
    case enableAll(Bool)
    case add(ColorRule)
    case update(ColorRule)
    case remove(UUID)
    /// 目标是移动后的下标，0 优先级最高。
    case move(UUID, to: Int)
    case retrySave
}

public enum ColorRulesError: String, ClassifiedError {
    case invalidRule, invalidChange, unreadable, unsupportedVersion, saveFailed

    public var errorClass: ErrorClass {
        switch self {
        case .invalidRule, .invalidChange: .logic
        case .unreadable, .unsupportedVersion, .saveFailed: .external
        }
    }

    public var localizedDescription: String { rawValue }
}

/// 只读快照。规则只在加载或修改时编译，系统类型归属按标识符限量缓存。
public struct ColorRuleSet: Sendable {
    public let isEnabled: Bool
    public let rules: [ColorRule]
    public internal(set) var saveError: ColorRulesError?
    private let compiled: [CompiledRule]
    private let kinds = FileKindCache()

    public init(rules: [ColorRule], isEnabled: Bool = true) throws(ColorRulesError) {
        var ids = Set<UUID>()
        var active: [CompiledRule] = []
        for rule in rules {
            guard ids.insert(rule.id).inserted, let entry = CompiledRule(rule) else {
                throw .invalidRule
            }
            if isEnabled && rule.isEnabled { active.append(entry) }
        }
        self.isEnabled = isEnabled
        self.rules = rules
        self.compiled = active
    }

    public func color(for item: FileItem) -> FileColor? {
        guard !compiled.isEmpty else { return nil }
        var input = MatchInput(item: item, kinds: kinds)
        for rule in compiled where rule.matches(&input) { return rule.color }
        return nil
    }
}

/// 唯一提交者。目录由 AppDelegate 构造注入，测试用独立夹具。
public actor ColorRulesStore {
    let file: URL
    var current: ColorRuleSet?

    public init(directory: URL) {
        file = directory.appending(path: "color-rules.json", directoryHint: .notDirectory)
    }

    /// 只将缺失档案视作首次使用。损坏或版本过高时拒绝覆盖。
    public func load() throws(ColorRulesError) -> ColorRuleSet {
        if let current { return current }
        let snapshot = try readArchive()
        current = snapshot
        return snapshot
    }

    /// 原子写失败时仍返回最新内存投影，saveError 供原位提示；下一次修改或 retrySave 重试。
    @discardableResult
    public func apply(_ command: ColorRulesCommand) throws(ColorRulesError) -> ColorRuleSet {
        let previous = try load()
        if case .retrySave = command, previous.saveError == nil { return previous }
        var next = try previous.applying(command)
        next.saveError = saveArchive(next)
        current = next
        return next
    }
}
