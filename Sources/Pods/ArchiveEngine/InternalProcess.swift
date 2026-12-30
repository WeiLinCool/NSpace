import Foundation
import NSpaceContracts

// 私有关注点：Process 物理驱动 —— 启动系统工具、捕获 stderr、协作式取消（terminate）。
// 子进程退出使用 terminationHandler，另用独立队列持续排空诊断管道，
// 不占用 Swift 并发协作线程池（同 Transfer 的 ioQueue 精神）。

struct ProcessResult {
    let status: Int32
    let stderr: String
}

extension ArchiveEngineNode {

    /// 运行一个系统工具直至退出；支持取消（外层 Task 取消 → SIGTERM 子进程）。
    /// - stdoutTo: 若提供，子进程 stdout 写入该文件句柄（gunzip -c 重定向解压产物用）。
    /// 返回退出码与 stderr 文本；启动失败（工具缺失/无权限）抛 external。
    func runTool(_ toolPath: String, _ arguments: [String], cwd: URL? = nil,
                 stdoutTo: FileHandle? = nil, stdinFrom: FileHandle? = nil) async throws -> ProcessResult {
        guard FileManager.default.isExecutableFile(atPath: toolPath) else {
            throw ArchiveError(.external, "系统工具缺失: \(toolPath)", path: toolPath)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = cwd }
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = stdoutTo ?? FileHandle.nullDevice
        process.standardInput = stdinFrom ?? FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            async let stderr = Self.drain(errPipe.fileHandleForReading)
            let status = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
                defer { try? errPipe.fileHandleForWriting.close() }
                do {
                    try process.run()
                    if Task.isCancelled, process.isRunning { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    cont.resume(throwing: ArchiveError(.external,
                        "无法启动工具 \(toolPath): \(error.localizedDescription)", path: toolPath))
                }
            }
            return await ProcessResult(status: status, stderr: stderr)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// 运行中持续排空，防止大量诊断填满管道阻塞退出。只保存摘要所需前缀。
    private static func drain(_ input: FileHandle) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var data = Data()
                while let block = try? input.read(upToCount: 8192), !block.isEmpty {
                    data.append(block.prefix(8192 - data.count))
                }
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    /// stderr 摘要（取非空首行，截断，供 external 错误携带）
    static func stderrSummary(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        let s = String(line ?? "").trimmingCharacters(in: .whitespaces)
        return s.count > 200 ? String(s.prefix(200)) + "…" : s
    }
}
