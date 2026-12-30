import Foundation
import NSpaceContracts
import ColorRulesEngine
import DirectoryReader

/// 只读桥接。两个目录都必须显式传入，不隐式访问用户偏好或应用支持目录。
func runColorRules(_ args: [String]) async {
    guard args.count == 2 else { fail("用法: nspace-probe colors <规则目录> <文件目录>") }
    // 空路径会被 Foundation 解析为当前目录。以 "-" 开头的目录可显式写成 "./-目录"。
    let unsafe = CharacterSet.controlCharacters.union(.newlines)
    guard args.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasPrefix("//")
        && !$0.contains("://") && $0.rangeOfCharacter(from: unsafe) == nil }) else {
        fail("请明确指定本地规则目录和文件目录")
    }
    // Store 将缺失的规则文件视作空规则，因此必须先区分目录不存在和目录内没有规则文件。
    let directories = args.map { URL(filePath: $0, directoryHint: .isDirectory).absoluteURL }
    for directory in directories {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isReadableFile(atPath: directory.path) else {
            fail("规则目录和文件目录必须存在且可读")
        }
    }
    do {
        let rules = try await ColorRulesStore(directory: directories[0]).load()
        let files = try await DirectoryReader().load(ReadRequest(directory: directories[1], includeHidden: true))
        for item in files.items {
            let name = item.name.rangeOfCharacter(from: unsafe) == nil ? item.name : "[已隐藏]"
            print("\(rules.color(for: item)?.rawValue ?? "-")\t\(name)")
        }
    } catch let error as any ClassifiedError {
        fail("着色检查失败: \(error.localizedDescription)")
    } catch {
        fail("着色检查失败: \(error.localizedDescription)")
    }
}
