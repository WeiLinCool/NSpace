import Darwin
import Foundation
import RemoteLocations

/// nspace-probe cloud-list <本地临时夹具目录> [相对子目录]。不读取账户、凭据或默认网盘。
func runCloudList(_ args: [String]) async {
    guard (1...2).contains(args.count) else { usage() }
    guard args.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasPrefix("//")
        && !$0.contains(":") && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
        fail("请指定本地临时夹具目录和可选的相对子目录")
    }
    let subdirectory = args.count == 2 ? args[1] : ""
    guard !subdirectory.hasPrefix("/"), let path = try? RemotePath(subdirectory) else {
        fail("无效的夹具相对子目录")
    }
    guard let endpoint = localFixture(args[0], directory: path) else {
        fail("仅允许 /tmp 或系统临时目录下独立、无符号链接的本地夹具")
    }
    let session = RemoteSession(kind: .cloudDrive)
    do {
        let settings = try RemoteSettings(kind: .cloudDrive, endpoint: endpoint)
        let root = try await session.connect(settings)
        let listing = path.isRoot ? root : try await session.navigate(to: path)
        await session.disconnect()

        let unsafe = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: ":@?=#"))
        for entry in listing.entries {
            let name = entry.name.rangeOfCharacter(from: unsafe) == nil ? entry.name : "[已隐藏]"
            let size = entry.size.map(String.init) ?? "-"
            print("\(entry.isDirectory ? "d" : "-") \(size)\t\(name)")
        }
        print("—— \(listing.entries.count) 项, 本地网盘夹具")
    } catch {
        await session.disconnect()
        let code = (error as? RemoteError)?.rawValue ?? (error is CancellationError ? "cancelled" : "localIO")
        fail("夹具列目录失败(\(code))")
    }
}

private func localFixture(_ argument: String, directory: RemotePath) -> URL? {
    // 只展开 macOS 固定的临时路径别名。不通过 resolvingSymlinksInPath 跟随用户链接。
    func physicalPath(_ path: String) -> String {
        path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private" + path : path
    }
    let path = physicalPath(URL(filePath: argument, directoryHint: .isDirectory).absoluteURL.path)
    let temp = physicalPath(FileManager.default.temporaryDirectory.path)
    guard path != temp, !path.contains("//"),
          !path.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) || $0.elementsEqual(".".utf8) }),
          path.hasPrefix("/private/tmp/") || path.hasPrefix(temp + "/") else { return nil }

    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    let root = open(path, flags)
    guard root >= 0 else { return nil }
    defer { close(root) }
    var volume = statfs()
    guard fstatfs(root, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
    if !directory.isRoot {
        let child = openat(root, directory.components.joined(separator: "/"), flags | O_RESOLVE_BENEATH)
        guard child >= 0 else { return nil }
        defer { close(child) }
        var other = statfs()
        guard fstatfs(child, &other) == 0, other.f_fsid.val == volume.f_fsid.val else { return nil }
    }
    return URL(filePath: path, directoryHint: .isDirectory)
}
