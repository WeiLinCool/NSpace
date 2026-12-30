import Foundation
import FolderSyncEngine

/// nspace-probe sync-compare <左目录> <右目录>。只比较，无执行或自动选向入口。
func runSyncCompare(_ args: [String]) async {
    guard args.count == 2 else { usage() }
    guard args.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasPrefix("//")
        && !$0.contains(":") && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
        fail("比较需要两个明确的本地目录")
    }
    let directories = args.map {
        URL(filePath: ($0 as NSString).expandingTildeInPath, directoryHint: .isDirectory).absoluteURL
    }
    do {
        let preview = try await FolderSyncNode.compare(left: directories[0], right: directories[1])
        let unsafe = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: ":@?=#"))
        var differences = 0
        for entry in preview.entries {
            if entry.difference != .identical { differences += 1 }
            let path = entry.relativePath.rangeOfCharacter(from: unsafe) == nil ? entry.relativePath : "[已隐藏]"
            let left = entry.left.map { String(describing: $0.kind) } ?? "-"
            let right = entry.right.map { String(describing: $0.kind) } ?? "-"
            print("\(entry.difference)\t\(left)\t\(right)\t\(path)")
        }
        print("—— \(preview.entries.count) 项, 差异或不支持 \(differences) 项")
    } catch let error as FolderSyncError {
        fail("比较失败(\(error.errorClass))，请检查两个目录是否可读、独立且不含链接路径")
    } catch {
        fail("比较未完成")
    }
}
