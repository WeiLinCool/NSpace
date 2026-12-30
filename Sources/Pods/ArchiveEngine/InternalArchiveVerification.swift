import Darwin
import Foundation

/// 系统工具可能成功退出但在暂存区内覆盖同名条目。用同卷的空索引树逐条核对，
/// 由实际文件系统裁决大小写和规范化冲突。内存只保留当前路径，不保留整包清单。
final class ArchiveVerification {
    private let output: ArchiveOutput
    private let markers: ArchiveOutput
    private var index: Int32 { markers.root }

    init(output: ArchiveOutput) throws {
        try output.validateLocation()
        self.output = output
        markers = try ArchiveOutput(directory: output.directory, purpose: .verify)
    }

    private static let failed = ArchiveError(.external, "无法核对解压内容，请检查目标目录是否可写")

    func verify(_ path: String, directory: Bool, size: Int64?) throws {
        let invalid = ArchiveError(.external, "归档内存在名称冲突或无法完整提取的条目：\(path)")
        guard path.utf8.first != 47, !path.utf8.contains(0) else { throw invalid }
        let parts = path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }
        if parts.isEmpty && directory { return }
        guard !parts.isEmpty, !parts.contains("..") else { throw invalid }
        var cursor = index
        defer { if cursor != index { close(cursor) } }
        for (offset, name) in parts.enumerated() {
            if offset == parts.count - 1 && !directory {
                let file = openat(cursor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw invalid }
                close(file)
            } else {
                let created = mkdirat(cursor, name, 0o700) == 0
                guard created || errno == EEXIST else { throw invalid }
                let next = openat(cursor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw invalid }
                if cursor != index { close(cursor) }
                cursor = next
                if !created {
                    // 隐式目录可能重复出现，不能把 "A/x" 和 "a/y" 合并到同一目录。
                    var actual = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                    guard fcntl(cursor, F_GETPATH, &actual) == 0,
                          let full = actual.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
                          (full as NSString).lastPathComponent == name else { throw invalid }
                }
            }
        }
        var info = stat()
        guard fstatat(output.root, parts.joined(separator: "/"), &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT == S_IFDIR) == directory else { throw invalid }
        if let size, info.st_mode & S_IFMT == S_IFREG, info.st_size != size { throw invalid }
    }

    /// Foundation 的 contentsOfDirectory 会隐去普通 ._ 文件。必须列出全部真实目录项。
    static func children(of output: ArchiveOutput, wrap: Bool) throws -> [URL] {
        try output.validateLocation()
        var children: [URL] = []
        try forEachName(in: output.root) { name in
            children.append(output.url.appendingPathComponent(name, isDirectory: false))
            return !wrap || children.count < 2
        }
        return children
    }

    /// 创建和发布都用原始目录项。回调返回 false 时提前结束。
    static func forEachName(in directory: Int32, _ visit: (String) throws -> Bool) throws {
        let fd = dup(directory)
        guard fd >= 0 else { throw failed }
        guard let stream = fdopendir(fd) else { close(fd); throw failed }
        defer { closedir(stream) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw ArchiveError(.external, "无法完整读取目录项") }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(validating: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard let name else { throw ArchiveError(.external, "无法无损识别目录项名称") }
            if name == "." || name == ".." { continue }
            if try !visit(name) { break }
        }
    }
}
