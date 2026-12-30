import Foundation
import NSpaceContracts

// 私有关注点：compress / extract 的物理实现。
// 关键设计——"暂存目录"落地：一切产物先写入目标目录内的隐藏暂存目录（同卷→原子 rename），
// 成功后再搬到最终落点；取消/出错只需删暂存目录，天然"不留半成品"（呼应铁律"取消清理半成品"）。

extension ArchiveEngineNode {

    // MARK: 压缩

    func compress(_ spec: OperationSpec, context: NodeContext, started: Date) async throws -> OperationReceipt {
        let fm = FileManager.default
        guard !spec.sources.isEmpty else {
            throw ArchiveError(.logic, "compress 需要至少一个源")
        }
        for src in spec.sources where !fm.fileExists(atPath: src.path) {
            throw ArchiveError(.external, "源不存在: \(src.lastPathComponent)", path: src.path)
        }
        let options = spec.archiveOptions ?? ArchiveOptions()
        let isTarGz = options.format.lowercased() == "tar.gz"
        let ext = isTarGz ? "tar.gz" : "zip"

        // 工具只接收相对名称。不同目录里的同名文件不能用首项的父目录替代。
        let sourcesParent = spec.sources[0].deletingLastPathComponent()
        var parent = stat()
        guard stat(sourcesParent.path, &parent) == 0,
              spec.sources.allSatisfy({ source in
                  var candidate = stat()
                  return source.isFileURL && !source.path.utf8.contains(0)
                      && !["", "/", ".", ".."].contains(source.lastPathComponent)
                      && stat(source.deletingLastPathComponent().path, &candidate) == 0
                      && candidate.st_dev == parent.st_dev && candidate.st_ino == parent.st_ino
              }) else {
            throw ArchiveError(.logic, "请只选择同一目录内的项目进行压缩")
        }
        let outputDir = spec.destination ?? sourcesParent
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: outputDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw ArchiveError(.external, "输出目录不可用: \(outputDir.lastPathComponent)", path: outputDir.path)
        }

        // 归档基名：显式 newName 优先；单源省扩展名取名；多源取共同父目录名（退化时兜底 Archive）
        let baseName: String
        if let n = spec.newName, !n.isEmpty {
            baseName = n
        } else if spec.sources.count == 1 {
            baseName = spec.sources[0].deletingPathExtension().lastPathComponent
        } else {
            let parentName = sourcesParent.lastPathComponent
            baseName = (parentName.isEmpty || parentName == "/") ? "Archive" : parentName
        }
        guard !baseName.utf8.contains(47), !baseName.utf8.contains(0),
              options.password?.utf8.contains(0) != true else {
            throw ArchiveError(.logic, "请检查归档名称和密码")
        }
        let finalName = uniqueArchiveName(base: baseName, ext: ext, in: outputDir)

        let tarInputs = isTarGz ? try TarInputs(spec.sources) : nil
        let inputBytes = tarInputs?.bytes ?? spec.sources.reduce(Int64(0)) { $0 + Self.treeSize($1) }
        context.report(.scanTotals(files: 1, bytes: inputBytes))
        context.report(.progress(filesDone: 0, bytesDone: 0, currentPath: finalName))

        // 暂存目录（目标目录内隐藏，同卷）；产物先落此处，成功再原子搬出
        let output = try ArchiveOutput(directory: outputDir, purpose: .archive)
        let stagedArchive = output.url.appendingPathComponent(finalName)

        // ./ 同时避免选项、stdin（"-"）和 bsdtar 的 @归档 展开。
        let names = spec.sources.map { "./" + $0.lastPathComponent }
        do {
            if let tarInputs {
                // tar 无内建加密：口令被忽略（Contract 已注明）
                try await runArchiveTool(Tools.tar,
                    ["-czf", stagedArchive.path] + tarInputs.options + ["-C", sourcesParent.path] + names)
                try tarInputs.verify(stagedArchive, relativeTo: sourcesParent)
            } else {
                var args = ["-r", "-q", "-nw", "-MM"]
                if let pw = options.password, !pw.isEmpty { args += ["-P", pw] }  // ZipCrypto 弱加密
                args += [stagedArchive.path, "--"] + names
                // cwd = 共同父目录 → 归档内为相对路径（不含绝对前缀）
                try await runArchiveTool(Tools.zip, args, cwd: sourcesParent)
            }
        } catch is CancellationError {
            throw CancellationError()   // defer 清理暂存目录（含 zip 的 zi* 临时文件），最终名从未出现
        }

        let landed = try output.publish(child: finalName, base: baseName, ext: ext)
        let landedName = landed.lastPathComponent
        // 进度以"已处理输入字节"为分子分母（Process 无细粒度，压缩后到达 100%）；归档实体见 createdURLs
        context.report(.progress(filesDone: 1, bytesDone: inputBytes, currentPath: landedName))
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: inputBytes,
                                duration: Date().timeIntervalSince(started), createdURLs: [landed])
    }

    // MARK: 解压

    func extract(_ spec: OperationSpec, context: NodeContext, started: Date) async throws -> OperationReceipt {
        guard !spec.sources.isEmpty else {
            throw ArchiveError(.logic, "extract 需要至少一个源")
        }
        let options = spec.archiveOptions ?? ArchiveOptions()

        var active = 0
        var created: [URL] = []
        var failures: [OperationFailure] = []
        var done = 0
        var bytesDone: Int64 = 0
        do {
            // 先整批预检。入队时的校验也必须在轮到节点执行时重新调用。
            for (index, src) in spec.sources.enumerated() {
                active = index
                guard Self.canBrowse(src), !src.path.utf8.contains(0) else {
                    throw ArchiveError(.logic, "无法识别的归档格式: \(src.lastPathComponent)", path: src.path)
                }
                var info = stat()
                guard lstat(src.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    throw ArchiveError(.external, "压缩包必须是已存在的普通文件，不接受目录或符号链接", path: src.path)
                }
                try spec.validateSource?(src)
            }

            let totalBytes = spec.sources.reduce(Int64(0)) { $0 + Self.fileSize($1) }
            context.report(.scanTotals(files: spec.sources.count, bytes: totalBytes))

            // 全部解码且校验通过前，不发布任何一包。
            var prepared: [PreparedExtraction] = []
            for (index, src) in spec.sources.enumerated() {
                active = index
                try Task.checkCancellation()
                context.report(.progress(filesDone: 0, bytesDone: 0, currentPath: src.lastPathComponent))
                prepared.append(try await prepareExtraction(src, options: options, validateSource: spec.validateSource))
            }
            if prepared.count > 1 {
                for (index, item) in prepared.enumerated() {
                    active = index
                    try item.validate()
                }
            }
            for (index, item) in prepared.enumerated() {
                active = index
                try item.publish(into: &created)
                done += 1
                bytesDone += item.identity.size
                context.report(.progress(filesDone: done, bytesDone: bytesDone, currentPath: item.archive.lastPathComponent))
            }
        } catch {
            // 带前置条件的命令即便尚未发布也回报失败源，内核据 failures 判定失败。
            // 保留旧调用和取消的抛错语义。已发布的文件可能已被用户编辑，不能按路径回删。
            guard !created.isEmpty || (spec.validateSource != nil && !(error is CancellationError)) else { throw error }
            let src = spec.sources[active]
            let classified = error as? any ClassifiedError
            let reason = error is CancellationError ? "已取消" : (classified?.localizedDescription ?? error.localizedDescription)
            let message = created.first.map {
                "\(src.lastPathComponent) 未完成：\(reason)。已保留 \(created.count) 项，首项为 \($0.path)"
            } ?? reason
            failures.append(OperationFailure(url: src, errorClass: classified?.errorClass ?? .external, message: message))
            for index in done..<spec.sources.count where index != active {
                failures.append(OperationFailure(url: spec.sources[index], errorClass: .external,
                                                 message: "同批归档未完成，该包未发布"))
            }
        }
        return OperationReceipt(id: context.operationID, filesDone: done, bytesDone: bytesDone,
                                duration: Date().timeIntervalSince(started), createdURLs: created, failures: failures)
    }

    private typealias SourceValidator = @Sendable (URL) throws -> Void

    private func prepareExtraction(_ archive: URL, options: ArchiveOptions,
                                   validateSource: SourceValidator?) async throws -> PreparedExtraction {
        guard let format = ArchiveFormat.detect(archive) else {
            throw ArchiveError(.logic, "无法识别的归档格式: \(archive.lastPathComponent)", path: archive.path)
        }
        guard archive.isFileURL, !archive.path.utf8.contains(0),
              options.password?.utf8.contains(0) != true else {
            throw ArchiveError(.logic, "请检查归档路径和密码")
        }
        let fd = try ArchiveBrowser.openFile(archive)
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        let identity = try ArchiveIdentity(fd)
        try identity.validateOpened(fd, at: archive, using: validateSource)
        let targetBaseDir = options.extractInto ?? archive.deletingLastPathComponent()
        try Self.makeDir(targetBaseDir)  // extractInto 可能尚不存在

        var output = try ArchiveOutput(directory: targetBaseDir, purpose: .extract)
        let staging = output.url

        // 落地到暂存目录
        do {
            switch format {
            case .zip:
                let zip = try ZIPDirectory(fd, browsing: false)
                let input = try zip.unzipInput(original: source, in: staging)
                var args = ["-o", "-q"]
                if let pw = options.password, !pw.isEmpty { args += ["-P", pw] }
                // Info-ZIP 会自己展开路径中的 []、*、?。给它可 seek 的字面量文件描述符。
                args += ["/dev/fd/0", "-d", staging.path]
                try await runArchiveTool(Tools.unzip, args, stdinFrom: input)
                let verifier = try ArchiveVerification(output: output)
                try zip.forEachPath(verifier.verify)
            case .tarGz, .tarBz2, .tarXz, .tar:
                output = try await extractTar(archive, format: format, source: source, output: output)
            case .gzip, .bzip2, .xz:
                try await extractSingleStream(archive, source: source, format: format, into: staging)
            }
        } catch is CancellationError {
            throw CancellationError()   // defer 清理暂存目录
        }

        // 暂存目录内的顶层条目 = 真实解出的顶层（比预读列表更可靠）
        let children = try ArchiveVerification.children(of: output, wrap: options.createWrapper)
        guard try ArchiveIdentity(fd) == identity else { throw ArchiveBrowser.changed }
        let wrapper = options.createWrapper && children.count > 1 ? Self.archiveStemName(archive, format: format) : nil
        return PreparedExtraction(archive: archive, identity: identity, output: output, children: children,
                                  wrapper: wrapper, validateSource: validateSource)
    }

    private struct PreparedExtraction {
        let archive: URL
        let identity: ArchiveIdentity
        let output: ArchiveOutput
        let children: [URL]
        let wrapper: String?
        let validateSource: SourceValidator?

        func validate() throws {
            try Task.checkCancellation()
            let current = try ArchiveBrowser.openFile(archive)
            defer { close(current) }
            guard try ArchiveIdentity(current) == identity else { throw ArchiveBrowser.changed }
            try identity.validateOpened(current, at: archive, using: validateSource)
            try output.validateLocation()
        }

        func publish(into landed: inout [URL]) throws {
            try validate()
            if let stem = wrapper {
                let base = ["", ".", ".."].contains(stem) ? "Archive" : stem
                landed.append(try output.publish(child: nil, base: base))
                return
            }
            for child in children {
                let ext = child.pathExtension
                let base = ext.isEmpty ? child.lastPathComponent : child.deletingPathExtension().lastPathComponent
                landed.append(try output.publish(child: child.lastPathComponent, base: base, ext: ext))
            }
        }
    }

    private func extractTar(_ archive: URL, format: ArchiveFormat, source: FileHandle,
                            output: ArchiveOutput) async throws -> ArchiveOutput {
        let fd = source.fileDescriptor
        if format == .tarGz { try GzipIntegrity.verify(fd, check: Task.checkCancellation) }
        func inspect(_ verifier: ArchiveVerification?) throws -> Bool {
            try source.seek(toOffset: 0)
            var literal = false, metadata = false
            _ = try ArchiveReader.scan(fd, archive: archive, format: format, check: Task.checkCancellation,
                                       wholeTarEntry: { path, directory, size, isMetadata in
                if isMetadata { metadata = true; return }
                if TarInputs.isSidecarName(path) { literal = true }
                try verifier?.verify(path, directory: directory, size: size)
            })
            return literal && !metadata
        }
        var result = output
        try source.seek(toOffset: 0)
        do {
            try await runArchiveTool(Tools.tar, ["-xf", "-", "--xattrs", "-C", output.url.path], stdinFrom: source)
        } catch let error as ArchiveError {
            // macOS tar 默认恢复 AppleDouble 属性。仅当包中只有普通 ._ 文件时，才可在
            // 独立暂存区关闭该选项重试，避免以丢失真正的元数据换取成功。
            guard try inspect(nil) else { throw error }
            try output.validateLocation()
            result = try ArchiveOutput(directory: output.directory, purpose: .extract)
            try source.seek(toOffset: 0)
            try await runArchiveTool(Tools.tar, ["-xf", "-", "--xattrs", "-C", result.url.path, "--options", "tar:!mac-ext"],
                                     stdinFrom: source)
        }
        _ = try inspect(ArchiveVerification(output: result))
        return result
    }

    /// 单流压缩（.gz/.bz2/.xz/.Z）：解压到暂存目录内的单个输出文件（stdout 重定向）
    private func extractSingleStream(_ archive: URL, source: FileHandle,
                                     format: ArchiveFormat, into staging: URL) async throws {
        let fm = FileManager.default
        let outName = ArchiveFormat.singleStreamOutputName(for: archive)
        guard !["", ".", ".."].contains(outName) else {
            throw ArchiveError(.external, "无法确定解压文件名，请先重命名压缩包")
        }
        let outURL = staging.appendingPathComponent(outName)
        guard fm.createFile(atPath: outURL.path, contents: Data()) else {
            throw ArchiveError(.external, "无法创建解压输出: \(outName)", path: outURL.path)
        }
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }
        switch format {
        case .gzip: try await runArchiveTool(Tools.gunzip, ["-c"], stdoutTo: handle, stdinFrom: source)
        case .bzip2: try await runArchiveTool(Tools.bunzip2, ["-c"], stdoutTo: handle, stdinFrom: source)
        case .xz: try await runArchiveTool(Tools.xz, ["-dc"], stdoutTo: handle, stdinFrom: source)
        default: break
        }
    }

    // MARK: 工具调用（退码分类）

    /// 运行归档工具并把退码归类：0=成功；取消=CancellationError；非0=external(带 stderr 摘要)
    private func runArchiveTool(_ tool: String, _ args: [String], cwd: URL? = nil,
                               stdoutTo: FileHandle? = nil, stdinFrom: FileHandle? = nil) async throws {
        let result = try await runTool(tool, args, cwd: cwd, stdoutTo: stdoutTo, stdinFrom: stdinFrom)
        if Task.isCancelled { throw CancellationError() }
        if result.status != 0 {
            let summary = Self.stderrSummary(result.stderr)
            let tail = summary.isEmpty ? "退出码 \(result.status)" : summary
            throw ArchiveError(.external, "\(URL(fileURLWithPath: tool).lastPathComponent) 失败: \(tail)")
        }
    }

    // MARK: 工具函数

    static func makeDir(_ url: URL) throws {
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        catch { throw ArchiveError(.external, "无法创建目录: \(url.lastPathComponent)", path: url.path) }
    }

    /// 单文件字节大小（失败按 0）
    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    /// 递归字节大小（压缩进度分母；失败按 0，装饰性不伤主链）
    static func treeSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
        }
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let f as URL in e {
                let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if v?.isRegularFile == true { total += Int64(v?.fileSize ?? 0) }
            }
        }
        return total
    }

    /// 归档"主干名"（去掉归档后缀，保留原大小写）——包裹文件夹命名用
    static func archiveStemName(_ url: URL, format: ArchiveFormat) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        let suffixes: [String]
        switch format {
        case .zip: suffixes = [".zip"]
        case .tarGz: suffixes = [".tar.gz", ".tgz"]
        case .tarBz2: suffixes = [".tar.bz2", ".tbz2", ".tbz"]
        case .tarXz: suffixes = [".tar.xz", ".txz"]
        case .tar: suffixes = [".tar"]
        case .gzip: suffixes = [".gz", ".z"]
        case .bzip2: suffixes = [".bz2"]
        case .xz: suffixes = [".xz"]
        }
        for s in suffixes where lower.hasSuffix(s) {
            return String(name.dropLast(s.count))
        }
        return name
    }
}
