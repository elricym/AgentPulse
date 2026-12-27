import CryptoKit
import Foundation

// MARK: - Engine choice

enum VoiceEngine: String, CaseIterable, Identifiable {
    case local
    case cohereAPI = "cohere-api"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local:     return T("本机", "This Mac")
        case .cohereAPI: return "Cohere API"
        }
    }

    var detail: String {
        switch self {
        case .local:     return T("transcribe.cpp + Nano Q4，音频不出本机、没有次数限制；一句话约 0.2 秒", "transcribe.cpp + Nano Q4. Audio stays on this Mac, with no limits. About 0.2 s a sentence.")
        case .cohereAPI: return T("音频上传到 Cohere；试用 Key 限 20 次/分钟、1000 次/月", "Audio is uploaded to Cohere. Trial keys allow 20 requests a minute and 1,000 a month.")
        }
    }
}

// MARK: - Model file

struct LocalModelSpec: Equatable {
    let displayName: String
    let fileName: String
    let url: URL
    let sha256: String
    let size: Int64

    /// Cohere Transcribe 2.0 Nano, Q4_K_M GGUF from handy-computer (Apache 2.0), pinned to a repo revision.
    static let nanoQ4 = LocalModelSpec(
        displayName: "Cohere Transcribe 2.0 Nano · Q4_K_M",
        fileName: "cohere-transcribe-2.0-nano-Q4_K_M.gguf",
        url: URL(string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q4_K_M.gguf")!,
        sha256: "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81",
        size: 334_728_224
    )
}

/// Where the local model lives (`~/.agent-pulse/models/`) and how a finished download is put in place.
struct LocalModelStore {
    let directory: URL
    let spec: LocalModelSpec

    static let standard = LocalModelStore(
        directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true),
        spec: .nanoQ4
    )

    var fileURL: URL { directory.appendingPathComponent(spec.fileName) }

    /// Installed means the file is there at the expected size (the hash is checked once, at install time).
    var isInstalled: Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value == spec.size
    }

    func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Verifies size and SHA-256 of a downloaded file, then moves it into place. The source is consumed either way.
    func install(downloadedFile: URL) throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: downloadedFile) }
        let size = (try? fm.attributesOfItem(atPath: downloadedFile.path)[.size] as? NSNumber)?.int64Value
        guard size == spec.size, try Self.sha256(of: downloadedFile) == spec.sha256 else {
            throw LocalTranscriberError.checksumMismatch
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.removeItem(at: fileURL)
        try fm.moveItem(at: downloadedFile, to: fileURL)
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Errors

enum LocalTranscriberError: LocalizedError, Equatable {
    case cliMissing
    case modelMissing
    case processFailed(exitCode: Int32, detail: String?)
    case timedOut
    case emptyTranscript
    case checksumMismatch
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliMissing:
            return T("app 里缺少 transcribe-cli，请装好 cmake 后重新 make package", "transcribe-cli is missing from the app. Install cmake, then run make package again.")
        case .modelMissing:
            return T("本地模型还没下载", "The local model is not downloaded")
        case let .processFailed(code, detail):
            return T("本地转写失败（退出码 \(code)）\(detail.map { "：\($0)" } ?? "")", "Local transcription failed (exit code \(code))\(detail.map { ": \($0)" } ?? "")")
        case .timedOut:
            return T("本地转写超时", "Local transcription timed out")
        case .emptyTranscript:
            return T("没有识别到语音", "No speech heard")
        case .checksumMismatch:
            return T("模型文件校验失败，请重新下载", "The model file is damaged. Download it again.")
        case let .downloadFailed(message):
            return T("模型下载失败：\(message)", "Model download failed: \(message)")
        }
    }
}

// MARK: - transcribe-cli runner

enum LocalTranscriber {
    /// `transcribe-cli` copied next to the app executable by scripts/build-app.sh.
    static var bundledCLI: URL? {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "transcribe-cli"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static func arguments(model: URL, audio: URL, output: URL, language: VoiceLanguage) -> [String] {
        var args = ["-q", "-m", model.path, "--timestamps", "none", "-o", output.path]
        if language != .auto {
            args += ["-l", language.rawValue]
        }
        args.append(audio.path)
        return args
    }

    /// Runs `transcribe-cli` on a 16 kHz mono WAV and returns the trimmed transcript.
    /// Cancelling the calling task terminates the process.
    static func transcribe(
        cli: URL,
        model: URL,
        audio: URL,
        language: VoiceLanguage,
        timeout: TimeInterval = 120
    ) async throws -> String {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("agentpulse-stt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let outputURL = workDir.appendingPathComponent("transcript.txt")
        let stdoutURL = workDir.appendingPathComponent("stdout.txt")
        fm.createFile(atPath: stdoutURL.path, contents: nil)
        // stdout goes to a file (no pipe buffer to fill up); stderr is ggml's Metal log, which we don't need.
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        defer { try? stdoutHandle.close() }

        let process = Process()
        process.executableURL = cli
        process.arguments = arguments(model: model, audio: audio, output: outputURL, language: language)
        process.standardOutput = stdoutHandle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let run = ProcessRun(process)
        let status = try await withTaskCancellationHandler {
            try await run.start(timeout: timeout)
        } onCancel: {
            run.terminate()
        }

        try Task.checkCancellation()
        if run.didTimeOut { throw LocalTranscriberError.timedOut }
        guard status == 0 else {
            let stdout = (try? String(contentsOf: stdoutURL, encoding: .utf8)) ?? ""
            throw LocalTranscriberError.processFailed(exitCode: status, detail: failureDetail(fromStdout: stdout))
        }
        let text = ((try? String(contentsOf: outputURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LocalTranscriberError.emptyTranscript }
        return text
    }

    /// One throwaway run on a second of silence. The first run of a freshly built `transcribe-cli`
    /// takes ~5 s (one-time Metal / first-launch work); doing it in the background means the first
    /// real dictation after `make restart` comes back as fast as the rest. What the model "hears" in
    /// the silence is discarded.
    static func warmUp(cli: URL, model: URL, timeout: TimeInterval = 60) async throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-warmup-\(UUID().uuidString).wav")
        try silenceWAV(seconds: 1).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        do {
            _ = try await transcribe(cli: cli, model: model, audio: audio, language: .zh, timeout: timeout)
        } catch LocalTranscriberError.emptyTranscript {
            // Expected for silence; the run itself is what warms things up.
        }
    }

    /// 16 kHz mono 16-bit PCM WAV of digital silence.
    static func silenceWAV(seconds: Double) -> Data {
        let sampleRate: UInt32 = 16_000
        let dataSize = UInt32((Double(sampleRate) * seconds).rounded()) * 2
        var wav = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + dataSize)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))      // fmt chunk size, PCM, mono
        append(sampleRate); append(sampleRate * 2)                    // sample rate, byte rate
        append(UInt16(2)); append(UInt16(16))                         // block align, bits per sample
        wav.append(contentsOf: Array("data".utf8)); append(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    /// The CLI reports problems as its last stdout line (e.g. `model: x.gguf -> file not found`).
    static func failureDetail(fromStdout stdout: String) -> String? {
        let last = stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return last.map { String($0.prefix(200)) }
    }
}

/// Bridges a `Process` to async/await with a timeout; safe to terminate from any thread.
private final class ProcessRun: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var timedOut = false
    private var terminated = false

    init(_ process: Process) {
        self.process = process
    }

    var didTimeOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return timedOut
    }

    func start(timeout: TimeInterval) async throws -> Int32 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { p in continuation.resume(returning: p.terminationStatus) }
            lock.lock()
            let cancelledEarly = terminated
            lock.unlock()
            if cancelledEarly {
                process.terminationHandler = nil
                continuation.resume(throwing: CancellationError())
                return
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let shouldKill = self.process.isRunning
                if shouldKill { self.timedOut = true }
                self.lock.unlock()
                if shouldKill { self.process.terminate() }
            }
        }
    }

    func terminate() {
        lock.lock()
        terminated = true
        lock.unlock()
        if process.isRunning { process.terminate() }
    }
}

// MARK: - Model download

/// Downloads the model to a temp file with progress; `onFinish` gets the temp file (caller installs it).
final class LocalModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedSize: Int64
    private let onProgress: @Sendable (Double) -> Void
    private let onFinish: @Sendable (Result<URL, Error>) -> Void
    private let lock = NSLock()
    private var downloadedFile: URL?
    private var failure: Error?
    private var session: URLSession?

    init(
        expectedSize: Int64,
        onProgress: @escaping @Sendable (Double) -> Void,
        onFinish: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.expectedSize = expectedSize
        self.onProgress = onProgress
        self.onFinish = onFinish
        super.init()
    }

    func start(url: URL, configuration: URLSessionConfiguration = .default) {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        session.downloadTask(with: url).resume()
    }

    func cancel() {
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedSize
        guard total > 0 else { return }
        onProgress(min(1, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted when this method returns, so move it out right away.
        lock.lock(); defer { lock.unlock() }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failure = LocalTranscriberError.downloadFailed("HTTP \(http.statusCode)")
            return
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-model-\(UUID().uuidString).gguf")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            downloadedFile = dest
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Result<URL, Error>
        if let error {
            result = .failure(error)
        } else if let failure {
            result = .failure(failure)
        } else if let downloadedFile {
            result = .success(downloadedFile)
        } else {
            result = .failure(LocalTranscriberError.downloadFailed(T("没有收到文件", "no file received")))
        }
        lock.unlock()
        session.finishTasksAndInvalidate()
        onFinish(result)
    }
}
