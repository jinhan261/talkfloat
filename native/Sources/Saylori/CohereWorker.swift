import Foundation
import SayloriCore

/// Only Nano failures qualify for automatic on-device fallback at startup.
struct CohereError: LocalizedError, Sendable {
    private let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One offline worker owns one Nano instance. A microphone toggle only opens or
/// closes its own stream, without reloading the model.
actor CohereWorker {
    static let shared = CohereWorker()
    static let root = URL.applicationSupportDirectory.appending(path: "TalkFloat/Cohere")
    static let missing = "Cohere Nano 需要本机的 MLX 环境和 Nano 权重。请检查资源目录。"

    private static var python: URL { root.appending(path: "runtime/bin/python") }
    private static var script: URL? { Bundle.main.url(forResource: "cohere_asr", withExtension: "py") }
    static var installed: Bool { missingResources.isEmpty }
    static var missingResources: [String] {
        missingResources(in: root, hasScript: script != nil)
    }
    static func missingResources(in directory: URL, hasScript: Bool) -> [String] {
        let manager = FileManager.default
        var result: [String] = []
        if !hasScript { result.append("应用内识别脚本") }
        if !manager.isExecutableFile(atPath: directory.appending(path: "runtime/bin/python").path) {
            result.append("Python 运行环境")
        }
        for (name, label) in [("model.safetensors", "Nano 权重"), ("config.json", "模型配置"), ("tokenizer.json", "分词器")] {
            if !manager.isReadableFile(atPath: directory.appending(path: "nano/" + name).path) {
                result.append(label)
            }
        }
        return result
    }

    struct Reply: Decodable, Sendable {
        let id: String
        let event: String
        let text: String?
        let start: Int?
        let end: Int?
        let reason: String?
    }
    private struct Request: Encodable, Sendable {
        let id: String
        let op: String
        var origin: String?
        var data: Data?
    }
    typealias Channel = AsyncThrowingStream<Reply, Error>
    private var channels: [String: Channel.Continuation] = [:]
    private var process: Process?
    private var writer: AsyncStream<Request>.Continuation?
    private var writeTask: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var pendingCancels: Set<String> = []
    private static let warmLimit: Duration = .seconds(180)
    private var warm = false
    private var retire: Task<Void, Never>?
    private static let maxAudioPackets = 64
    private var queuedAudio = 0

    /// While a meeting is paused, keep the loaded model for a few minutes.
    /// Turning this off releases an unused worker immediately.
    func keepWarm(_ enabled: Bool) {
        warm = enabled
        if channels.isEmpty { release() }
    }

    private func release() {
        retire?.cancel()
        retire = nil
        guard warm, process != nil else { shutdown(); return }
        retire = Task { [weak self] in
            do { try await Task.sleep(for: Self.warmLimit) } catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        guard channels.isEmpty else { return }
        warm = false
        shutdown()
    }

    func open(_ id: String, origin: AudioOrigin) throws -> Channel {
        try Task.checkCancellation()
        retire?.cancel()
        retire = nil
        if process == nil { try launch() }
        let pair = Channel.makeStream(bufferingPolicy: .bufferingOldest(40))
        pair.continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason { Task { await self?.close(id) } }
        }
        channels[id] = pair.continuation
        do {
            try send(id, operation: "open", origin: origin)
            return pair.stream
        } catch {
            // The worker never received this open, so no cancel is needed.
            channels.removeValue(forKey: id)?.finish(throwing: error)
            if channels.isEmpty { shutdown() }
            throw error
        }
    }

    func send(_ id: String, operation: String, audio: Data? = nil, origin: AudioOrigin? = nil) throws {
        guard channels[id] != nil, let writer, operation != "pcm" || queuedAudio < Self.maxAudioPackets,
              case .enqueued = writer.yield(Request(id: id, op: operation, origin: origin?.rawValue, data: audio)) else {
            throw CohereError("Cohere 处理积压或已停止。请结束后重新开始。")
        }
        if operation == "pcm" { queuedAudio += 1 }
    }

    func close(_ id: String, error: Error = CancellationError()) {
        guard let stream = channels.removeValue(forKey: id) else { return }
        if !channels.isEmpty || warm {
            pendingCancels.insert(id)
            flushCancels()
        }
        stream.finish(throwing: error)
        if channels.isEmpty { release() }
    }

    // If audio filled the pipe, enqueue cancellation as soon as a slot opens.
    // The control message must follow the corresponding open in FIFO order.
    private func flushCancels() {
        while let id = pendingCancels.first, let writer,
              case .enqueued = writer.yield(Request(id: id, op: "cancel")) {
            pendingCancels.remove(id)
        }
    }

    private func willWrite(_ request: Request, to task: Process) -> Bool {
        guard process === task else { return false }
        if request.op == "pcm" { queuedAudio -= 1 }
        flushCancels()
        return true
    }

    private func launch() throws {
        guard Self.installed, let script = Self.script else { throw CohereError(Self.missing) }
        let task = Process()
        task.executableURL = Self.python
        task.arguments = ["-I", "-B", "-u", script.path, Self.root.path]
        task.currentDirectoryURL = Self.root
        task.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                            "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
                            "TMPDIR": FileManager.default.temporaryDirectory.path]
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        // Keep arbitrary library output (paths, transcripts) out of diagnostics.
        // The worker sends just an exception class over its structured channel.
        task.standardError = FileHandle.nullDevice
        let sink = input.fileHandleForWriting
        // A child exiting during a write must surface as an error, never SIGPIPE.
        guard fcntl(sink.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CohereError("Cohere 无法建立本地音频通道。")
        }
        do { try task.run() }
        catch { throw CohereError("Cohere 无法启动。请检查本机 MLX 环境。") }
        process = task
        // Reserve control slots for both channels even at the audio limit.
        let requests = AsyncStream<Request>.makeStream(bufferingPolicy: .bufferingOldest(Self.maxAudioPackets + 4))
        writer = requests.continuation
        writeTask = Task.detached(priority: .userInitiated) { [weak self, stream = requests.stream] in
            defer { try? sink.close() }
            let encoder = JSONEncoder()
            do {
                for await request in stream {
                    guard !Task.isCancelled, await self?.willWrite(request, to: task) == true else { return }
                    var data = try encoder.encode(request)
                    data.append(10)
                    try sink.write(contentsOf: data)
                }
            } catch {
                await self?.failed(task, message: "Cohere 音频通道已断开。请重新开始。")
            }
        }
        reader = Task.detached(priority: .userInitiated) { [weak self, source = output.fileHandleForReading] in
            defer { try? source.close() }
            do {
                for try await line in source.bytes.lines {
                    guard !Task.isCancelled else { return }
                    let reply = try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
                    await self?.receive(reply, from: task)
                }
            } catch {
                await self?.failed(task, message: "Cohere 返回的识别结果不可用。请重新开始。")
                return
            }
            await self?.failed(task, message: "Cohere 意外退出。请检查本机 MLX 环境和可用内存。")
        }
    }

    private func receive(_ reply: Reply, from task: Process) {
        guard process === task else { return }
        if reply.id.isEmpty && reply.event == "error" {
            let message: String
            switch reply.reason {
            case "ImportError", "ModuleNotFoundError": message = "Cohere 启动失败，请检查本机 MLX 环境。"
            case "FileNotFoundError", "PermissionError": message = "Cohere 无法读取本机模型，请检查资源目录和权限。"
            case "MemoryError": message = "Cohere 可用内存不足，请关闭占用较大的应用后重试。"
            default: message = "Cohere 启动或识别失败。请检查运行环境和可用内存。"
            }
            failed(task, message: message)
            return
        }
        guard let stream = channels[reply.id] else { return }
        switch reply.event {
        case "done":
            stream.finish()
        case "error":
            close(reply.id, error: CohereError("Cohere 未能继续识别，已保留收到的文字。"))
            return
        default:
            switch stream.yield(reply) {
            case .enqueued: break
            case .dropped: close(reply.id, error: CohereError("Cohere 字幕处理积压，已停止该路收听。"))
            case .terminated: close(reply.id)
            @unknown default: close(reply.id)
            }
            return
        }
        channels.removeValue(forKey: reply.id)
        if channels.isEmpty { release() }
    }

    private func failed(_ task: Process, message: String) {
        guard process === task else { return }
        for stream in channels.values { stream.finish(throwing: CohereError(message)) }
        channels.removeAll()
        shutdown()
    }

    private func shutdown() {
        retire?.cancel()
        retire = nil
        writer?.finish()
        writer = nil
        writeTask?.cancel()
        writeTask = nil
        pendingCancels.removeAll()
        queuedAudio = 0
        reader?.cancel()
        reader = nil
        if let child = process, child.isRunning {
            child.terminate()
            // An unresponsive decoder can continue holding GPU memory. Only
            // escalate for this exact child, never the next worker instance.
            Task.detached {
                try? await Task.sleep(for: .seconds(2))
                let pid = child.processIdentifier
                if pid > 1, child.isRunning { _ = kill(pid, SIGKILL) }
            }
        }
        process = nil
    }
}
