import Foundation

private struct Archive: Codable {
    let version: Int
    let isEnabled: Bool
    let rules: [ColorRule]
}

extension ColorRulesStore {
    func readArchive() throws(ColorRulesError) -> ColorRuleSet {
        do {
            let data = try Data(contentsOf: file)
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.version == 1 else { throw ColorRulesError.unsupportedVersion }
            return try ColorRuleSet(rules: archive.rules, isEnabled: archive.isEnabled)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return try ColorRuleSet(rules: [])
        } catch ColorRulesError.unsupportedVersion {
            throw .unsupportedVersion
        } catch {
            throw .unreadable
        }
    }

    func saveArchive(_ snapshot: ColorRuleSet) -> ColorRulesError? {
        do {
            let archive = Archive(version: 1, isEnabled: snapshot.isEnabled, rules: snapshot.rules)
            let data = try JSONEncoder().encode(archive)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return nil
        } catch {
            return .saveFailed
        }
    }
}

extension ColorRuleSet {
    func applying(_ command: ColorRulesCommand) throws(ColorRulesError) -> ColorRuleSet {
        var updated = rules
        var enabled = isEnabled
        switch command {
        case .enableAll(let value):
            enabled = value
        case .add(let rule):
            updated.append(rule)
        case .update(let rule):
            guard let i = updated.firstIndex(where: { $0.id == rule.id }) else { throw .invalidChange }
            updated[i] = rule
        case .remove(let id):
            guard let i = updated.firstIndex(where: { $0.id == id }) else { throw .invalidChange }
            updated.remove(at: i)
        case .move(let id, let target):
            guard let source = updated.firstIndex(where: { $0.id == id }),
                  updated.indices.contains(target) else { throw .invalidChange }
            let rule = updated.remove(at: source)
            updated.insert(rule, at: target)
        case .retrySave:
            return self
        }
        return try ColorRuleSet(rules: updated, isEnabled: enabled)
    }
}
