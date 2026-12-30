import Foundation
import NSpaceContracts

private extension String {
    /// 与区域设置无关，保留变音符号及首尾空格。普通 ASCII 文件名避免桥接到 NSString。
    var ruleKey: String {
        utf8.allSatisfy { $0 < 128 } ? lowercased() : folding(options: .caseInsensitive, locale: nil)
    }
}

/// 一次匹配仅对需要的字段折叠大小写，名称和类型均来自目录快照。
struct MatchInput {
    let item: FileItem
    let kinds: FileKindCache
    lazy var name = item.name.ruleKey
    lazy var typeID = item.contentTypeID?.ruleKey
    lazy var kind = commonKind()
    var isFolder: Bool { item.isDirectory && !item.isPackage }

    /// 保留无类型信息时 .ts 作为源码的回退；已明确标为 MPEG 传输流时按视频处理。
    private mutating func commonKind() -> ColorRule.Match? {
        guard !item.isDirectory, !item.isPackage else { return nil }
        if let id = typeID, case .known(let match) = kinds.resolve(id) { return match }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        switch name[name.index(after: dot)...] {
        case "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tif", "tiff",
             "svg", "bmp", "ico", "avif", "dng", "raw", "jxl", "cr2": return .image
        case "mp4", "mov", "m4v", "mkv", "webm", "mpg", "mpeg", "avi", "flv",
             "mts", "m2ts", "ogv": return .video
        case "mp3", "wav", "m4a", "aac", "flac", "aif", "aiff", "ogg", "opus", "alac": return .audio
        case "zip", "tar", "gz", "gzip", "tgz", "xz", "bz2", "tbz2", "lzma", "zst", "7z", "rar": return .archive
        case "txt", "md", "markdown", "rtf", "csv", "tsv", "json", "yaml", "yml",
             "xml", "html", "log", "swift", "py", "js", "ts", "sh", "css", "c", "cpp",
             "h", "hpp", "m", "mm", "java", "zsh": return .text
        default: return nil
        }
    }
}

struct CompiledRule: Sendable {
    let match: ColorRule.Match
    let color: FileColor
    private let value: String
    private let suffixes: [String]

    init?(_ rule: ColorRule) {
        match = rule.match
        color = rule.color
        let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rule.match.requiresValue ? !trimmed.isEmpty : rule.value.isEmpty,
              !rule.value.contains("/"), !rule.value.contains(where: \.isNewline) else { return nil }
        value = (match == .typeIdentifier ? trimmed : rule.value).ruleKey
        var list: [String] = []
        if match == .extensions {
            let tokens = value.split(omittingEmptySubsequences: false) { ",，;；".contains($0) }
            for token in tokens {
                var ext = token.trimmingCharacters(in: .whitespacesAndNewlines)
                if ext.hasPrefix("*.") { ext.removeFirst(2) }
                else if ext.hasPrefix(".") { ext.removeFirst() }
                guard !ext.isEmpty, !ext.hasPrefix("."), !ext.hasSuffix("."), !ext.contains(".."),
                      !ext.contains(where: { $0.isWhitespace || $0 == "*" || $0 == "?" }) else { return nil }
                list.append("." + ext)
            }
        } else if match == .typeIdentifier,
                  value.contains(where: { $0.isWhitespace || $0 == "*" || $0 == "?" }) {
            return nil
        }
        suffixes = list
    }

    func matches(_ input: inout MatchInput) -> Bool {
        switch match {
        case .extensions:
            guard !input.isFolder else { return false }
            // .env 本身没有扩展名；.env.local 与 bundle.app 则可按 local、app 匹配。
            let name = input.name
            return suffixes.contains { name != $0 && name.hasSuffix($0) }
        case .nameIs: return input.name == value
        case .nameContains: return input.name.contains(value)
        case .nameBegins: return input.name.hasPrefix(value)
        case .nameEnds: return input.name.hasSuffix(value)
        case .typeIdentifier: return input.typeID == value
        case .file: return !input.item.isDirectory && !input.item.isPackage && !input.item.isSymlink
        case .folder: return input.isFolder
        case .package: return input.item.isPackage
        case .symlink: return input.item.isSymlink
        // 部分卷的 isHiddenKey 不包含点前缀文件（DirectoryReader 临时夹具实测）。
        case .hidden: return input.item.isHidden || input.item.name.hasPrefix(".")
        case .image, .video, .audio, .archive, .text: return input.kind == match
        }
    }
}
