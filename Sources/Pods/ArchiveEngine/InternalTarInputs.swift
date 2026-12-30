import Darwin
import Foundation

/// macOS tar 默认把所有 ._ 名称留给 AppleDouble，甚至会成功写出空包。
/// 用原始目录项计数，不跟随链接，也不把整棵输入树载入内存。
struct TarInputs {
    private(set) var bytes: Int64 = 0
    private var entries = 0
    private var literalNames = 0

    init(_ sources: [URL]) throws {
        for source in sources { try visit(source) }
    }

    /// bsdtar 按文件名字节识别前缀，组合字符不能改变判断。
    static func isSidecarName(_ path: String) -> Bool {
        (path as NSString).lastPathComponent.utf8.starts(with: "._".utf8)
    }

    private mutating func visit(_ source: URL) throws {
        try Task.checkCancellation()
        var info = stat()
        let unavailable = ArchiveError(.external, "无法完整读取归档输入", path: source.path)
        guard lstat(source.path, &info) == 0 else { throw unavailable }
        entries += 1
        if Self.isSidecarName(source.lastPathComponent) { literalNames += 1 }
        switch info.st_mode & S_IFMT {
        case S_IFREG: bytes += info.st_size
        case S_IFDIR:
            let directory = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw unavailable }
            defer { close(directory) }
            try ArchiveVerification.forEachName(in: directory) { name in
                try visit(source.appendingPathComponent(name, isDirectory: false))
                return true
            }
        default: break
        }
    }

    /// 只有存在字面 ._ 名称时才切换到 PAX 扩展属性，避免与自动生成的伴随文件同名。
    var options: [String] { literalNames == 0 ? [] : ["--no-mac-metadata", "--xattrs"] }

    func verify(_ archive: URL, relativeTo parent: URL) throws {
        guard literalNames > 0 else { return }
        let fd = try ArchiveBrowser.openFile(archive)
        defer { close(fd) }
        var actual = 0, literals = 0
        _ = try ArchiveReader.scan(fd, archive: archive, format: .tarGz, check: Task.checkCancellation,
                                   compareLiteralFilesIn: parent, wholeTarEntry: { name, _, _, metadata in
            guard !metadata else {
                throw ArchiveError(.external, "输入文件与 AppleDouble 元数据无法区分，未创建归档：\(name)")
            }
            actual += 1
            if Self.isSidecarName(name) { literals += 1 }
        })
        guard actual == entries, literals == literalNames else {
            throw ArchiveError(.external, "压缩包中的项目与输入不一致，未创建归档")
        }
    }
}
