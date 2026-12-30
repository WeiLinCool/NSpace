import Synchronization
import UniformTypeIdentifiers

/// 每份规则快照独立持有。缓存的是标识符的归属，不能把某个文件的扩展名回退
/// 结果记在标识符下（许多完全不同的文件都可能是 public.data）。
final class FileKindCache: Sendable {
    static let capacity = 256

    enum Resolution: Sendable {
        case known(ColorRule.Match?)
        case useExtension
    }

    private struct Entries {
        var values: [String: Resolution] = [:]
        var order: [String] = []
        var oldest = 0

        mutating func insert(_ result: Resolution, for id: String) {
            if order.count == FileKindCache.capacity {
                values.removeValue(forKey: order[oldest])
                order[oldest] = id
                oldest = (oldest + 1) % order.count
            } else {
                order.append(id)
            }
            values[id] = result
        }
    }

    private let entries = Mutex(Entries())
    private let classify: @Sendable (String) -> Resolution

    init(classify: @escaping @Sendable (String) -> Resolution = FileKindCache.systemKind) {
        self.classify = classify
    }

    func resolve(_ id: String) -> Resolution {
        // 通用占位和按扩展名合成的动态标识符不挤占缓存。
        guard !id.isEmpty, id != "public.data", id != "public.item", id != "public.content",
              !id.hasPrefix("dyn.") else { return .useExtension }
        return entries.withLock { cache in
            if let hit = cache.values[id] { return hit }
            let result = classify(id)
            cache.insert(result, for: id)
            return result
        }
    }

    private static func systemKind(_ id: String) -> Resolution {
        // 保留常见类型的离线路径，类型服务不可用时仍能识别无扩展名文件。
        switch id {
        case "public.image", "public.jpeg", "public.png", "public.heic", "public.heif",
             "public.tiff", "public.svg-image", "com.compuserve.gif", "org.webmproject.webp":
            return .known(.image)
        case "public.movie", "public.video", "public.mpeg-4", "com.apple.quicktime-movie",
             "public.mpeg-2-transport-stream", "public.avchd-mpeg-2-transport-stream":
            return .known(.video)
        case "public.audio", "public.mp3", "public.aiff-audio", "public.mpeg-4-audio",
             "com.microsoft.waveform-audio":
            return .known(.audio)
        case "public.archive", "public.zip-archive", "org.gnu.gnu-zip-archive",
             "public.tar-archive", "com.apple.archive":
            return .known(.archive)
        case "public.text", "public.plain-text", "public.utf8-plain-text", "public.source-code",
             "public.c-source", "public.c-plus-plus-source", "public.c-header", "public.c-plus-plus-header",
             "public.swift-source", "public.objective-c-source", "public.objective-c-plus-plus-source",
             "public.json", "public.xml", "public.html", "public.rtf", "net.daringfireball.markdown":
            return .known(.text)
        default: break
        }
        guard let type = UTType(id) else { return .useExtension }
        if type.conforms(to: .image) { return .known(.image) }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .known(.video) }
        if type.conforms(to: .audio) { return .known(.audio) }
        if type.conforms(to: .archive) { return .known(.archive) }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) { return .known(.text) }
        // 类型服务不可用时，部分内建 UTI 仍可构造，却连 public.data 等父类都查不到。
        // 这时仍按文件名回退。已知的其他类型（如 PDF）则不被冲突后缀覆盖。
        return type.supertypes.isEmpty ? .useExtension : .known(nil)
    }
}
