import Foundation
import NSpaceContracts

// 私有关注点：四种本地操作的物理实现（真实 FileManager 副作用；错误就地三分类）

extension LocalOpsNode {

    // MARK: 重命名（同目录排他改名；FG-6 失败由 UI 侧原子回滚）

    private static func pathExistsOrSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    func renameEntry(_ spec: OperationSpec, context: NodeContext, started: Date) throws -> OperationReceipt {
        guard spec.sources.count == 1, let src = spec.sources.first,
              src.isFileURL, !src.path.utf8.contains(0) else {
            throw LocalOpsError(.logic, "rename 需要恰好一个源")
        }
        guard let newName = spec.newName, !newName.isEmpty else {
            throw LocalOpsError(.logic, "rename 需要非空新名")
        }
        guard !newName.contains("/"), !newName.utf8.contains(0), newName != ".", newName != ".." else {
            throw LocalOpsError(.logic, "非法文件名: \(newName)")
        }
        try spec.validateSources()
        guard Self.pathExistsOrSymlink(src) else {
            throw LocalOpsError(.external, "源不存在: \(src.lastPathComponent)", path: src.path)
        }
        let parent = src.deletingLastPathComponent()
        let dst = parent.appendingPathComponent(newName)
        // 字节完全一致：无操作
        if dst.lastPathComponent == src.lastPathComponent && dst.path == src.path {
            return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0,
                                    duration: Date().timeIntervalSince(started), createdURLs: [src])
        }
        context.report(.scanTotals(files: 1, bytes: 0))
        // 排队和进度回调都可能让原路径换人。最后一次检查紧邻系统调用；
        // 由文件系统排他检查落点，APFS 仅大小写变化也无需中转。
        try spec.validateSource?(src)
        guard renamex_np(src.path, dst.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST {
                throw LocalOpsError(.external, "已存在同名项: \(newName)", path: dst.path)
            }
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            throw LocalOpsError(.external, "重命名失败: \(error.localizedDescription)", path: src.path)
        }
        context.report(.progress(filesDone: 1, bytesDone: 0, currentPath: dst.path))
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 0,
                                duration: Date().timeIntervalSince(started), createdURLs: [dst])
    }

    // MARK: 新建文件夹 / 新建文件（重名自动追加序号；结果 URL 回传供选中+重命名）

    func createEntry(_ spec: OperationSpec, context: NodeContext, isDirectory: Bool,
                     defaultBase: String, started: Date) throws -> OperationReceipt {
        let fm = FileManager.default
        guard let dir = spec.destination else {
            throw LocalOpsError(.logic, "新建需要 destination 目录")
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw LocalOpsError(.external, "目标目录不可用: \(dir.lastPathComponent)", path: dir.path)
        }
        let raw = (spec.newName?.isEmpty == false) ? spec.newName! : defaultBase
        // 带内容时（⌘V 粘成新文件）名字里有扩展名，必须拆开去重：
        // 否则 uniqueName(ext: "") 会产出「粘贴的文本.txt 2」而不是「粘贴的文本 2.txt」。
        // 不带内容时口径完全不变（既有 newFile 断言不受影响）。
        let name: String
        if spec.contents != nil {
            let ext = (raw as NSString).pathExtension
            let stem = (raw as NSString).deletingPathExtension
            name = uniqueName(base: stem.isEmpty ? defaultBase : stem, ext: ext, in: dir)
        } else {
            name = uniqueName(base: raw, ext: "", in: dir)
        }
        let url = dir.appendingPathComponent(name)
        let bytes = Int64(spec.contents?.count ?? 0)
        context.report(.scanTotals(files: 1, bytes: bytes))
        do {
            if isDirectory {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                guard fm.createFile(atPath: url.path, contents: spec.contents ?? Data()) else {
                    throw LocalOpsError(.external, "无法创建文件: \(name)", path: url.path)
                }
            }
        } catch let e as LocalOpsError {
            throw e
        } catch {
            throw LocalOpsError(.external, "新建失败: \(error.localizedDescription)", path: url.path)
        }
        context.report(.progress(filesDone: 1, bytesDone: bytes, currentPath: url.path))
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: bytes,
                                duration: Date().timeIntervalSince(started), createdURLs: [url])
    }

    // MARK: 移到废纸篓（记录 原URL→回收站URL 对供撤销）

    func trashEntries(_ spec: OperationSpec, context: NodeContext, started: Date,
                      move: (URL) throws -> URL = { source in
                          var resulting: NSURL?
                          try FileManager.default.trashItem(at: source, resultingItemURL: &resulting)
                          return (resulting as URL?) ?? source
                      }) throws -> OperationReceipt {
        let fm = FileManager.default
        guard !spec.sources.isEmpty else {
            throw LocalOpsError(.logic, "trash 需要至少一个源")
        }
        try spec.validateSources()
        context.report(.scanTotals(files: spec.sources.count, bytes: 0))
        var pairs: [TrashedItem] = []
        var failures: [OperationFailure] = []
        var done = 0
        // 逐项容错，不首错即终止。
        // 旧版任一项失败就 throw，已经**真落地**的那些随 throw 一起丢：内核只在成功路径存回执，
        // UI 拿到 nil，于是既不注册撤销、也不弹吐司、也不报错——用户的文件真进了废纸篓
        // 却撤不回、也不知情。废纸篓可浏览之后这条路更好走（篓里的项本身就动不了）。
        for src in spec.sources {
            guard fm.fileExists(atPath: src.path) else {
                failures.append(OperationFailure(url: src, errorClass: .external,
                                                 message: "源不存在: \(src.lastPathComponent)"))
                continue
            }
            let trashed: URL
            do {
                // 前一项移入废纸篓期间，后一项仍可能被同名替换。
                try spec.validateSource?(src)
                trashed = try move(src)
            } catch {
                failures.append(OperationFailure(url: src, errorClass: .external,
                                                 message: "移到废纸篓失败: \(error.localizedDescription)"))
                continue
            }
            pairs.append(TrashedItem(original: src, trashed: trashed))
            done += 1
            context.report(.progress(filesDone: done, bytesDone: 0, currentPath: src.path))
        }
        // 一件都没做成 = 真正的失败，不许粉饰成"部分成功"
        if pairs.isEmpty, let first = failures.first {
            throw LocalOpsError(first.errorClass, first.message, path: first.url.path)
        }
        return OperationReceipt(id: context.operationID, filesDone: done, bytesDone: 0,
                                duration: Date().timeIntervalSince(started),
                                trashedItems: pairs, failures: failures)
    }
}
