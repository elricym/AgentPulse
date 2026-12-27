import Foundation
import Testing
@testable import AgentPulse

private func tempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// 3-byte "model" so store/controller tests don't need the real 335 MB file.
private let tinySpec = LocalModelSpec(
    displayName: "tiny",
    fileName: "tiny.gguf",
    url: URL(string: "https://example.invalid/tiny.gguf")!,
    sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", // sha256("abc")
    size: 3
)

/// A bash stand-in for transcribe-cli: records its args next to itself, finds `-o`, then runs `body`.
func fakeCLI(_ body: String) throws -> (cli: URL, dir: URL) {
    let dir = try tempDir("agentpulse-fakecli")
    let cli = dir.appendingPathComponent("transcribe-cli")
    let script = """
    #!/bin/bash
    printf '%s\\n' "$@" > "$(dirname "$0")/args.txt"
    out=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-o" ]; then out="$a"; fi
      prev="$a"
    done
    \(body)
    """
    try script.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    return (cli, dir)
}

// MARK: - Arguments / output parsing

@Suite("LocalTranscriber arguments")
struct LocalTranscriberArgumentTests {
    private let model = URL(fileURLWithPath: "/m/model.gguf")
    private let audio = URL(fileURLWithPath: "/a/speech.wav")
    private let output = URL(fileURLWithPath: "/o/transcript.txt")

    @Test func passesLanguageHint() {
        #expect(LocalTranscriber.arguments(model: model, audio: audio, output: output, language: .zh) == [
            "-q", "-m", "/m/model.gguf", "--timestamps", "none", "-o", "/o/transcript.txt", "-l", "zh", "/a/speech.wav",
        ])
        #expect(LocalTranscriber.arguments(model: model, audio: audio, output: output, language: .en).contains("en"))
    }

    @Test func autoLanguageOmitsHint() {
        let args = LocalTranscriber.arguments(model: model, audio: audio, output: output, language: .auto)
        #expect(!args.contains("-l"))
        #expect(!args.contains("auto"))
        #expect(args.last == "/a/speech.wav")
    }

    @Test func failureDetailIsLastNonEmptyStdoutLine() {
        let stdout = "audio: a.wav\n  samples: 10\nmodel: m.gguf -> file not found\n\n  \n"
        #expect(LocalTranscriber.failureDetail(fromStdout: stdout) == "model: m.gguf -> file not found")
        #expect(LocalTranscriber.failureDetail(fromStdout: "") == nil)
        #expect(LocalTranscriber.failureDetail(fromStdout: String(repeating: "x", count: 500))?.count == 200)
    }

    @Test func errorDescriptions() {
        #expect(LocalTranscriberError.modelMissing.errorDescription == "本地模型还没下载")
        #expect(LocalTranscriberError.processFailed(exitCode: 1, detail: "boom").errorDescription == "本地转写失败（退出码 1）：boom")
        #expect(LocalTranscriberError.processFailed(exitCode: 2, detail: nil).errorDescription == "本地转写失败（退出码 2）")
        #expect(LocalTranscriberError.downloadFailed("HTTP 404").errorDescription == "模型下载失败：HTTP 404")
        #expect(LocalTranscriberError.cliMissing.errorDescription?.contains("make package") == true)
    }
}

// MARK: - Process runner against a fake CLI

@Suite("LocalTranscriber.transcribe (fake CLI)")
struct LocalTranscriberProcessTests {
    private let model = URL(fileURLWithPath: "/tmp/model.gguf")
    private let audio = URL(fileURLWithPath: "/tmp/speech.wav")

    @Test func returnsTrimmedOutputFileAndPassesArguments() async throws {
        let (cli, dir) = try fakeCLI(#"printf '  让Codex review 一下\n\n' > "$out"; echo "text: from stdout is ignored""#)
        defer { try? FileManager.default.removeItem(at: dir) }

        let text = try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh)

        #expect(text == "让Codex review 一下")
        let args = try String(contentsOf: dir.appendingPathComponent("args.txt"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(args.first == "-q")
        #expect(args.contains("/tmp/model.gguf"))
        #expect(args.suffix(3) == ["-l", "zh", "/tmp/speech.wav"])
    }

    @Test func blankOutputIsEmptyTranscript() async throws {
        let (cli, dir) = try fakeCLI(#"printf '  \n' > "$out""#)
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: LocalTranscriberError.emptyTranscript) {
            try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh)
        }
    }

    @Test func missingOutputFileIsEmptyTranscript() async throws {
        let (cli, dir) = try fakeCLI("exit 0")
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: LocalTranscriberError.emptyTranscript) {
            try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh)
        }
    }

    @Test func nonZeroExitReportsLastStdoutLine() async throws {
        let (cli, dir) = try fakeCLI(#"echo "audio: speech.wav"; echo "model: model.gguf -> file not found"; exit 1"#)
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: LocalTranscriberError.processFailed(exitCode: 1, detail: "model: model.gguf -> file not found")) {
            try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh)
        }
    }

    @Test func largeStdoutAndStderrDoNotBlock() async throws {
        // Mirrors ggml's chatty Metal log: well past a 64 KB pipe buffer on both streams.
        let (cli, dir) = try fakeCLI(#"""
        head -c 300000 /dev/zero | tr '\0' 'e' >&2
        head -c 300000 /dev/zero | tr '\0' 'o'
        printf 'ok' > "$out"
        """#)
        defer { try? FileManager.default.removeItem(at: dir) }

        let text = try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .en, timeout: 10)
        #expect(text == "ok")
    }

    @Test func slowProcessTimesOut() async throws {
        let (cli, dir) = try fakeCLI("exec sleep 30")
        defer { try? FileManager.default.removeItem(at: dir) }
        let started = Date()

        await #expect(throws: LocalTranscriberError.timedOut) {
            try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh, timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func cancellingTheTaskTerminatesTheProcess() async throws {
        let (cli, dir) = try fakeCLI("exec sleep 30")
        defer { try? FileManager.default.removeItem(at: dir) }
        let started = Date()

        let task = Task {
            try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh, timeout: 60)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func missingExecutableThrows() async {
        let missing = URL(fileURLWithPath: "/nonexistent/transcribe-cli-\(UUID().uuidString)")
        await #expect(throws: (any Error).self) {
            try await LocalTranscriber.transcribe(cli: missing, model: model, audio: audio, language: .zh)
        }
    }

    @Test func cleansUpItsTempFiles() async throws {
        let (cli, dir) = try fakeCLI(#"echo "$out" > "$(dirname "$0")/outpath.txt"; printf 'x' > "$out""#)
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await LocalTranscriber.transcribe(cli: cli, model: model, audio: audio, language: .zh)

        let outPath = try String(contentsOf: dir.appendingPathComponent("outpath.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!FileManager.default.fileExists(atPath: outPath))
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: outPath).deletingLastPathComponent().path))
    }
}

// MARK: - Model store

@Suite("LocalModelStore")
struct LocalModelStoreTests {
    @Test func sha256MatchesKnownVector() throws {
        let dir = try tempDir("agentpulse-sha")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: file)
        #expect(try LocalModelStore.sha256(of: file) == tinySpec.sha256)
    }

    @Test func installVerifiesAndMovesFile() throws {
        let dir = try tempDir("agentpulse-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalModelStore(directory: dir.appendingPathComponent("models"), spec: tinySpec)
        let download = dir.appendingPathComponent("download.tmp")
        try Data("abc".utf8).write(to: download)
        #expect(!store.isInstalled)

        try store.install(downloadedFile: download)

        #expect(store.isInstalled)
        #expect(try Data(contentsOf: store.fileURL) == Data("abc".utf8))
        #expect(!FileManager.default.fileExists(atPath: download.path))
    }

    @Test(arguments: ["abd", "abcd", ""])
    func installRejectsWrongContent(content: String) throws {
        let dir = try tempDir("agentpulse-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalModelStore(directory: dir.appendingPathComponent("models"), spec: tinySpec)
        let download = dir.appendingPathComponent("download.tmp")
        try Data(content.utf8).write(to: download)

        #expect(throws: LocalTranscriberError.checksumMismatch) { try store.install(downloadedFile: download) }
        #expect(!store.isInstalled)
        #expect(!FileManager.default.fileExists(atPath: download.path))
    }

    @Test func installReplacesExistingFile() throws {
        let dir = try tempDir("agentpulse-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalModelStore(directory: dir, spec: tinySpec)
        try Data("zzzz".utf8).write(to: store.fileURL)
        #expect(!store.isInstalled) // wrong size

        let download = dir.appendingPathComponent("download.tmp")
        try Data("abc".utf8).write(to: download)
        try store.install(downloadedFile: download)

        #expect(store.isInstalled)
        #expect(try Data(contentsOf: store.fileURL) == Data("abc".utf8))
    }

    @Test func removeDeletesModel() throws {
        let dir = try tempDir("agentpulse-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalModelStore(directory: dir, spec: tinySpec)
        try Data("abc".utf8).write(to: store.fileURL)
        #expect(store.isInstalled)

        store.remove()

        #expect(!store.isInstalled)
    }

    @Test func nanoSpecIsPinned() {
        let spec = LocalModelSpec.nanoQ4
        #expect(spec.url.lastPathComponent == spec.fileName)
        #expect(spec.url.absoluteString.contains("/resolve/e964315c3683c5c767418452ccce0819f455ac11/"))
        #expect(spec.sha256.count == 64)
        #expect(spec.size == 334_728_224)
        #expect(LocalModelStore.standard.fileURL.path.hasSuffix("/.agent-pulse/models/\(spec.fileName)"))
    }
}

// MARK: - Downloader

/// Separate from `StubURLProtocol` so these tests can run in parallel with the Cohere ones.
final class DownloadStubProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: (Int, Data)] = [:]

    static func register(path: String, status: Int, body: Data) {
        lock.lock(); defer { lock.unlock() }
        responses[path] = (status, body)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let (status, body) = Self.responses[request.url!.path] ?? (404, Data())
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("LocalModelDownloader")
struct LocalModelDownloaderTests {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var progress: [Double] = []
    }

    private func download(path: String, expectedSize: Int64) async -> (Result<URL, Error>, [Double]) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DownloadStubProtocol.self]
        let box = Box()
        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            let downloader = LocalModelDownloader(
                expectedSize: expectedSize,
                onProgress: { p in box.lock.lock(); box.progress.append(p); box.lock.unlock() },
                onFinish: { continuation.resume(returning: $0) }
            )
            downloader.start(url: URL(string: "https://models.test\(path)")!, configuration: config)
        }
        box.lock.lock(); defer { box.lock.unlock() }
        return (result, box.progress)
    }

    @Test func successHandsBackTempFileWithBody() async throws {
        let path = "/ok-\(UUID().uuidString).gguf"
        let body = Data((0..<4096).map { UInt8($0 % 251) })
        DownloadStubProtocol.register(path: path, status: 200, body: body)

        let (result, progress) = await download(path: path, expectedSize: Int64(body.count))

        let file = try result.get()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == body)
        #expect(progress.last == 1.0)
        #expect(progress.allSatisfy { (0...1).contains($0) })
    }

    @Test func httpErrorFails() async {
        let path = "/missing-\(UUID().uuidString).gguf"
        DownloadStubProtocol.register(path: path, status: 404, body: Data("Not Found".utf8))

        let (result, _) = await download(path: path, expectedSize: 10)

        #expect(throws: LocalTranscriberError.downloadFailed("HTTP 404")) { try result.get() }
    }
}

// MARK: - Controller with the local engine

@MainActor
@Suite("VoiceInputController local engine")
struct VoiceInputControllerLocalTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-voice-local-\(UUID().uuidString)")
    private let suiteName = "agentpulse.tests.local.\(UUID().uuidString)"
    private let fakeCLI = URL(fileURLWithPath: "/usr/bin/true")

    private var store: LocalModelStore { LocalModelStore(directory: dir.appendingPathComponent("models"), spec: tinySpec) }

    private func makeController(cliURL: URL?, apiKey: String? = nil) -> (VoiceInputController, UserDefaults) {
        let keyStore = CohereAPIKeyStore(url: dir.appendingPathComponent("cohere-api-key"))
        if let apiKey { keyStore.save(apiKey) }
        let defaults = UserDefaults(suiteName: suiteName)!
        return (VoiceInputController(keyStore: keyStore, localStore: store, cliURL: cliURL, defaults: defaults), defaults)
    }

    private func installTinyModel() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: store.fileURL)
    }

    private func cleanUp(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func localIsTheDefaultEngine() {
        let (voice, defaults) = makeController(cliURL: fakeCLI)
        defer { cleanUp(defaults) }
        #expect(voice.engine == .local)
        #expect(voice.engineLabel == "本机 Nano")
    }

    @Test func engineIsPersisted() {
        let (voice, defaults) = makeController(cliURL: fakeCLI)
        defer { cleanUp(defaults) }

        voice.engine = .cohereAPI

        #expect(defaults.string(forKey: VoiceInputController.engineKey) == "cohere-api")
        #expect(voice.engineLabel == "Cohere Transcribe 2.0 Nano")
        let reloaded = VoiceInputController(keyStore: voice.keyStore, localStore: store, cliURL: fakeCLI, defaults: defaults)
        #expect(reloaded.engine == .cohereAPI)
    }

    @Test func missingCLIBlocksRecording() {
        let (voice, defaults) = makeController(cliURL: nil)
        defer { cleanUp(defaults) }

        #expect(voice.setupProblem == LocalTranscriberError.cliMissing.errorDescription)
        #expect(voice.toggle(target: "master") { _ in } == false)
        #expect(voice.failureMessage(for: "master") == LocalTranscriberError.cliMissing.errorDescription)
        #expect(voice.phase == .idle)
    }

    @Test func missingModelBlocksRecordingUntilInstalled() throws {
        let (voice, defaults) = makeController(cliURL: fakeCLI)
        defer { cleanUp(defaults) }

        #expect(!voice.localModelInstalled)
        #expect(voice.toggle(target: "peek:1") { _ in } == false)
        #expect(voice.failureMessage(for: "peek:1") == "本地模型还没下载")

        try installTinyModel()
        voice.refreshLocalModel()

        #expect(voice.localModelInstalled)
        #expect(voice.setupProblem == nil)
        #expect(voice.failureMessage(for: "peek:1") == nil)
    }

    @Test func removingModelMakesItMissingAgain() throws {
        try installTinyModel()
        let (voice, defaults) = makeController(cliURL: fakeCLI)
        defer { cleanUp(defaults) }
        #expect(voice.localModelInstalled)

        voice.removeLocalModel()

        #expect(!voice.localModelInstalled)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(voice.setupProblem == "本地模型还没下载")
    }

    @Test func switchingToAReadyEngineClearsSetupFailure() {
        let (voice, defaults) = makeController(cliURL: fakeCLI, apiKey: "key")
        defer { cleanUp(defaults) }
        voice.toggle(target: "master") { _ in }
        #expect(voice.failureMessage(for: "master") != nil)

        voice.engine = .cohereAPI

        #expect(voice.setupProblem == nil)
        #expect(voice.failureMessage(for: "master") == nil)
    }

    @Test func switchingToAnotherUnreadyEngineKeepsFailure() {
        let (voice, defaults) = makeController(cliURL: fakeCLI)
        defer { cleanUp(defaults) }
        voice.toggle(target: "master") { _ in }

        voice.engine = .cohereAPI

        #expect(voice.setupProblem == "未配置 Cohere API Key")
        #expect(voice.failureMessage(for: "master") != nil)
    }

    @Test func apiEngineIgnoresLocalSetup() {
        let (voice, defaults) = makeController(cliURL: nil, apiKey: "key")
        defer { cleanUp(defaults) }
        voice.engine = .cohereAPI
        #expect(voice.setupProblem == nil)
    }
}

// MARK: - Warm-up

@Suite("LocalTranscriber.warmUp")
struct LocalWarmUpTests {
    @Test func silenceWAVIsValid16kMonoPCM() {
        let wav = LocalTranscriber.silenceWAV(seconds: 1)
        #expect(wav.count == 44 + 32_000)
        #expect(wav.prefix(4) == Data("RIFF".utf8))
        #expect(wav[8..<16] == Data("WAVEfmt ".utf8))
        func u32(_ at: Int) -> UInt32 { wav[at..<at + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        func u16(_ at: Int) -> UInt16 { UInt16(wav[at]) | UInt16(wav[at + 1]) << 8 }
        #expect(u32(4) == UInt32(wav.count - 8))
        #expect(u16(20) == 1)        // PCM
        #expect(u16(22) == 1)        // mono
        #expect(u32(24) == 16_000)   // sample rate
        #expect(u16(34) == 16)       // bits per sample
        #expect(wav[36..<40] == Data("data".utf8))
        #expect(u32(40) == 32_000)
        #expect(wav.dropFirst(44).allSatisfy { $0 == 0 })
    }

    @Test func emptyTranscriptCountsAsWarm() async throws {
        let (cli, dir) = try fakeCLI("exit 0")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await LocalTranscriber.warmUp(cli: cli, model: URL(fileURLWithPath: "/tmp/m.gguf"))
        let args = try String(contentsOf: dir.appendingPathComponent("args.txt"), encoding: .utf8)
        #expect(args.contains("/tmp/m.gguf"))
    }

    @Test func hallucinatedTextIsDiscarded() async throws {
        let (cli, dir) = try fakeCLI(#"printf '一个人在户外。' > "$out""#)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await LocalTranscriber.warmUp(cli: cli, model: URL(fileURLWithPath: "/tmp/m.gguf"))
    }

    @Test func cleansUpSilenceFile() async throws {
        let (cli, dir) = try fakeCLI(#"echo "${@: -1}" > "$(dirname "$0")/audio.txt""#)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await LocalTranscriber.warmUp(cli: cli, model: URL(fileURLWithPath: "/tmp/m.gguf"))
        let audio = try String(contentsOf: dir.appendingPathComponent("audio.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(audio.hasSuffix(".wav"))
        #expect(!FileManager.default.fileExists(atPath: audio))
    }

    @Test func processFailureThrows() async throws {
        let (cli, dir) = try fakeCLI("echo 'model: m.gguf -> file not found'; exit 1")
        defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: LocalTranscriberError.processFailed(exitCode: 1, detail: "model: m.gguf -> file not found")) {
            try await LocalTranscriber.warmUp(cli: cli, model: URL(fileURLWithPath: "/tmp/m.gguf"))
        }
    }
}

@MainActor
@Suite("VoiceInputController warm-up")
struct VoiceInputControllerWarmUpTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-warm-\(UUID().uuidString)")
    private let suiteName = "agentpulse.tests.warm.\(UUID().uuidString)"
    private var store: LocalModelStore { LocalModelStore(directory: dir.appendingPathComponent("models"), spec: tinySpec) }

    /// Fake CLI that appends a line to runs.txt on every invocation.
    private func makeController(installModel: Bool, cliBody: String = "") throws -> (VoiceInputController, UserDefaults, URL) {
        if installModel {
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            try Data("abc".utf8).write(to: store.fileURL)
        }
        let (cli, cliDir) = try fakeCLI(#"echo run >> "$(dirname "$0")/runs.txt"; "# + cliBody)
        let defaults = UserDefaults(suiteName: suiteName)!
        let voice = VoiceInputController(
            keyStore: CohereAPIKeyStore(url: dir.appendingPathComponent("k")), localStore: store, cliURL: cli, defaults: defaults
        )
        return (voice, defaults, cliDir)
    }

    private func runCount(_ cliDir: URL) -> Int {
        ((try? String(contentsOf: cliDir.appendingPathComponent("runs.txt"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    private func cleanUp(_ defaults: UserDefaults, _ cliDir: URL) {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: cliDir)
    }

    @Test func warmsUpOnceWhenReady() async throws {
        let (voice, defaults, cliDir) = try makeController(installModel: true)
        defer { cleanUp(defaults, cliDir) }

        voice.warmUpLocalEngineIfReady()
        voice.warmUpLocalEngineIfReady() // already running: ignored
        await waitUntil { voice.localEngineWarmedUp }

        #expect(voice.localEngineWarmedUp)
        voice.warmUpLocalEngineIfReady()
        voice.refreshLocalModel()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(runCount(cliDir) == 1)
    }

    @Test func skipsWithoutModelThenRunsAfterInstall() async throws {
        let (voice, defaults, cliDir) = try makeController(installModel: false)
        defer { cleanUp(defaults, cliDir) }

        voice.warmUpLocalEngineIfReady()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(runCount(cliDir) == 0)

        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: store.fileURL)
        voice.refreshLocalModel() // what a finished download does

        await waitUntil { voice.localEngineWarmedUp }
        #expect(voice.localEngineWarmedUp)
        #expect(runCount(cliDir) == 1)
    }

    @Test func skipsOnAPIEngineThenRunsWhenSwitchingToLocal() async throws {
        let (voice, defaults, cliDir) = try makeController(installModel: true)
        defer { cleanUp(defaults, cliDir) }

        voice.engine = .cohereAPI
        voice.warmUpLocalEngineIfReady()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(runCount(cliDir) == 0)

        voice.engine = .local
        await waitUntil { voice.localEngineWarmedUp }
        #expect(voice.localEngineWarmedUp)
        #expect(runCount(cliDir) == 1)
    }

    @Test func failedWarmUpCanBeRetried() async throws {
        let (voice, defaults, cliDir) = try makeController(installModel: true, cliBody: "exit 3")
        defer { cleanUp(defaults, cliDir) }

        voice.warmUpLocalEngineIfReady()
        await waitUntil { runCount(cliDir) == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!voice.localEngineWarmedUp)

        voice.warmUpLocalEngineIfReady()
        await waitUntil { runCount(cliDir) == 2 }
        #expect(runCount(cliDir) == 2)
    }
}

// MARK: - Real transcribe-cli (runs only when the built CLI and the downloaded model are present)

private let builtCLI: URL? = {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let buildDir = root.appendingPathComponent(".build")
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: buildDir.path)) ?? []
    return entries.filter { $0.hasPrefix("transcribe-cpp-") }
        .map { buildDir.appendingPathComponent($0).appendingPathComponent("bin/transcribe-cli") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}()

@Suite("transcribe-cli end to end", .enabled(if: builtCLI != nil && LocalModelStore.standard.isInstalled))
struct LocalTranscriberEndToEndTests {
    private func synthesize(_ text: String, voice: String) throws -> (URL, URL) {
        let dir = try tempDir("agentpulse-e2e")
        let aiff = dir.appendingPathComponent("speech.aiff")
        let wav = dir.appendingPathComponent("speech.wav")
        for (tool, args) in [
            ("/usr/bin/say", ["-v", voice, "-o", aiff.path, text]),
            ("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]),
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
        }
        return (wav, dir)
    }

    @Test func transcribesChineseWithEnglishTerms() async throws {
        let (wav, dir) = try synthesize("让 Codex review 一下刚才的改动。", voice: "Tingting")
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = Date()
        let text = try await LocalTranscriber.transcribe(
            cli: try #require(builtCLI), model: LocalModelStore.standard.fileURL, audio: wav, language: .zh
        )

        #expect(text.contains("Codex"))
        #expect(text.contains("review"))
        #expect(text.contains("改动"))
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func warmUpRunsAgainstRealCLI() async throws {
        try await LocalTranscriber.warmUp(cli: try #require(builtCLI), model: LocalModelStore.standard.fileURL)
    }

    @Test func transcribesEnglish() async throws {
        let (wav, dir) = try synthesize("Please run the unit tests.", voice: "Samantha")
        defer { try? FileManager.default.removeItem(at: dir) }

        let text = try await LocalTranscriber.transcribe(
            cli: try #require(builtCLI), model: LocalModelStore.standard.fileURL, audio: wav, language: .en
        )

        #expect(text.lowercased().contains("unit tests"))
    }
}
