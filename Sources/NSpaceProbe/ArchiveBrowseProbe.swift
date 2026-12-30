import Foundation
import ArchiveEngine

/// nspace-probe archive-list <本地压缩包> [包内相对目录]。仅列本层，不解压。
func runArchiveList(_ args: [String]) async {
    guard (1...2).contains(args.count) else { usage() }
    guard args.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasPrefix("//")
        && !$0.contains(":") && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
        fail("请指定本地压缩包和可选的包内相对目录")
    }
    let archive = URL(filePath: (args[0] as NSString).expandingTildeInPath, directoryHint: .notDirectory).absoluteURL
    let parent = args.count == 2 ? args[1] : ""
    guard !parent.hasPrefix("/"), !parent.contains("\\"),
          !parent.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) || $0.elementsEqual(".".utf8) })
    else { fail("包内目录必须是相对路径") }
    guard ArchiveEngineNode.canBrowse(archive) else { fail("无法浏览该归档格式") }

    do {
        let listing = try await ArchiveEngineNode().browse(archive)
        // children 对空目录和不存在的目录都返回 []，先核对目录项。
        guard parent.isEmpty || listing.entries.contains(where: { $0.path == parent && $0.isDirectory }) else {
            fail("包内目录不存在或不是目录")
        }
        let entries = listing.children(of: parent)
        let unsafe = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: ":@?=#"))
        for entry in entries {
            let name = entry.name.rangeOfCharacter(from: unsafe) == nil ? entry.name : "[已隐藏]"
            let size = entry.size.map(String.init) ?? "-"
            print("\(entry.isDirectory ? "d" : "-") \(size)\t\(name)\(entry.isEncrypted ? "\t加密" : "")")
        }
        print("—— \(entries.count) 项, 格式 \(listing.format)")
    } catch let error as ArchiveError {
        fail("归档浏览失败(\(error.errorClass))，请检查文件是否可读且格式有效")
    } catch {
        fail("归档浏览未完成")
    }
}
