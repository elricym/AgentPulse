import AVFoundation
import AppKit
import SwiftUI

// MARK: - Settings

enum CohereTranscribeModel: String, CaseIterable, Identifiable {
    case nano = "cohere-transcribe-2.0-nano"
    case full = "cohere-transcribe-2.0"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nano: return "Transcribe 2.0 Nano"
        case .full: return "Transcribe 2.0"
        }
    }

    var detail: String {
        switch self {
        case .nano: return T("450M，更快；中英混说时错字明显更多", "450M. Faster, but makes more mistakes when Chinese and English mix.")
        case .full: return T("2B，更准，中英夹杂的指令推荐用它；走 API 时延迟差别不大", "2B. More accurate and better for mixed Chinese and English. About as quick through the API.")
        }
    }
}

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case zh
    case en
    case auto

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zh:   return T("中文", "Chinese")
        case .en:   return "English"
        case .auto: return T("自动检测", "Detect")
        }
    }

    var detail: String {
        switch self {
        case .zh:   return T("中文为主，夹带英文术语也按中文识别", "Mostly Chinese, with English terms mixed in")
        case .en:   return T("纯英文", "English only")
        case .auto: return T("4 秒以下的短句容易判错语言，日常建议直接选定", "Often wrong for clips under 4 seconds. Choosing a language works better.")
        }
    }
}

// MARK: - Cohere client

enum CohereTranscribeError: LocalizedError, Equatable {
    case missingAPIKey
    case http(status: Int, message: String?)
    case emptyTranscript
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return T("未配置 Cohere API Key", "No Cohere API key")
        case let .http(status, message):
            switch status {
            case 401, 498:
                return T("Cohere API Key 无效（\(status)）", "The Cohere API key is not valid (\(status))")
            case 429:
                return T("触发 Cohere 限流（试用 Key：20 次/分钟、1000 次/月）", "Cohere rate limit reached (trial keys: 20 a minute, 1,000 a month)")
            default:
                return T("Cohere 转写失败（\(status)）\(message.map { "：\($0)" } ?? "")", "Cohere transcription failed (\(status))\(message.map { ": \($0)" } ?? "")")
            }
        case .emptyTranscript:
            return T("没有识别到语音", "No speech heard")
        case .invalidResponse:
            return T("Cohere 返回了无法解析的结果", "Cohere returned a result that could not be read")
        }
    }
}

enum CohereTranscribeClient {
    static let endpoint = URL(string: "https://api.cohere.com/v2/audio/transcriptions")!

    /// Uploads a WAV file to Cohere's `/v2/audio/transcriptions` and returns the transcript text.
    static func transcribe(
        fileURL: URL,
        apiKey: String,
        model: CohereTranscribeModel,
        language: VoiceLanguage,
        session: URLSession = .shared
    ) async throws -> String {
        let (request, body) = makeRequest(audio: try Data(contentsOf: fileURL), apiKey: apiKey, model: model, language: language)
        let (data, response) = try await session.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse else { throw CohereTranscribeError.invalidResponse }
        return try parseResponse(data: data, statusCode: http.statusCode)
    }

    /// Builds the multipart request (`model`, `language`, `file`) and its body.
    static func makeRequest(
        audio: Data,
        apiKey: String,
        model: CohereTranscribeModel,
        language: VoiceLanguage,
        boundary: String = "AgentPulse-\(UUID().uuidString)"
    ) -> (URLRequest, Data) {
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        func appendField(_ name: String, _ value: String) {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }
        appendField("model", model.rawValue)
        appendField("language", language.rawValue)
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n")
        append("Content-Type: audio/wav\r\n\r\n")
        body.append(audio)
        append("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return (request, body)
    }

    /// Maps a Cohere response to the trimmed transcript, or to a `CohereTranscribeError`.
    static func parseResponse(data: Data, statusCode: Int) throws -> String {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(statusCode) else {
            let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (json?["message"] as? String) ?? raw.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
            throw CohereTranscribeError.http(status: statusCode, message: message)
        }
        guard let text = json?["text"] as? String else { throw CohereTranscribeError.invalidResponse }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CohereTranscribeError.emptyTranscript }
        return trimmed
    }
}

// MARK: - API key storage

/// Cohere API key kept in a plain 0600 file. The ad-hoc signed build changes identity on every rebuild,
/// so a Keychain item would prompt for access after each `make restart`.
struct CohereAPIKeyStore {
    let url: URL

    static let standard = CohereAPIKeyStore(
        url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
            .appendingPathComponent("cohere-api-key")
    )

    func read() -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Saves the trimmed key; an empty key deletes the file.
    func save(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        if trimmed.isEmpty {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: url.path, contents: Data(trimmed.utf8), attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Controller

/// Push-to-talk voice input shared by every text field: one recording at a time, keyed by a target ID
/// so only the field that started it shows the recording / transcribing state.
@MainActor
final class VoiceInputController: NSObject, ObservableObject {
    static let shared = VoiceInputController()

    enum Phase: Equatable {
        case idle
        case recording(startedAt: Date)
        case transcribing
    }

    enum ModelDownloadState: Equatable {
        case idle
        case downloading(progress: Double)
        case verifying
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var activeTarget: String?
    /// Last failure, shown on the button of the field that hit it until that button is pressed again.
    @Published private(set) var failure: (target: String, message: String)?
    @Published private(set) var hasAPIKey: Bool
    @Published private(set) var micPermission: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var localModelInstalled: Bool
    @Published private(set) var modelDownload: ModelDownloadState = .idle
    /// Set once a warm-up run of the local engine has finished this launch.
    @Published private(set) var localEngineWarmedUp = false

    @Published var engine: VoiceEngine {
        didSet {
            defaults.set(engine.rawValue, forKey: Self.engineKey)
            clearSetupFailureIfResolved()
            warmUpLocalEngineIfReady()
        }
    }
    @Published var model: CohereTranscribeModel {
        didSet { defaults.set(model.rawValue, forKey: Self.modelKey) }
    }
    @Published var language: VoiceLanguage {
        didSet { defaults.set(language.rawValue, forKey: Self.languageKey) }
    }

    /// 16 kHz mono 16-bit WAV is 32 KB/s; Cohere caps uploads at 25 MB (~13 min), so stop at 10 min.
    static let maxRecordingSeconds: TimeInterval = 600
    /// Recordings shorter than this are treated as an accidental tap and not transcribed.
    static let minRecordingSeconds = VoiceClip.shortest
    static let engineKey = "agentpulse.voice.engine"
    static let modelKey = "agentpulse.voice.model"
    static let languageKey = "agentpulse.voice.language"

    let keyStore: CohereAPIKeyStore
    let localStore: LocalModelStore
    /// `transcribe-cli` inside the app bundle; nil when the build could not produce it.
    let cliURL: URL?
    private let defaults: UserDefaults
    /// Whether `failure` is a "not set up yet" message that should vanish once setup is fixed.
    private var failureNeedsSetup = false
    private var downloader: LocalModelDownloader?
    private var warmUpTask: Task<Void, Never>?

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var onText: ((String) -> Void)?
    private var transcribeTask: Task<Void, Never>?

    init(
        keyStore: CohereAPIKeyStore = .standard,
        localStore: LocalModelStore = .standard,
        cliURL: URL? = LocalTranscriber.bundledCLI,
        defaults: UserDefaults = .standard
    ) {
        self.keyStore = keyStore
        self.localStore = localStore
        self.cliURL = cliURL
        self.defaults = defaults
        engine = defaults.string(forKey: Self.engineKey).flatMap(VoiceEngine.init(rawValue:)) ?? .local
        model = defaults.string(forKey: Self.modelKey).flatMap(CohereTranscribeModel.init(rawValue:)) ?? .nano
        language = defaults.string(forKey: Self.languageKey).flatMap(VoiceLanguage.init(rawValue:)) ?? .zh
        hasAPIKey = keyStore.read() != nil
        localModelInstalled = localStore.isInstalled
        super.init()
    }

    // MARK: Setup

    /// What is still missing before the current engine can transcribe, or nil when ready.
    var setupProblem: String? {
        switch engine {
        case .local:
            if cliURL == nil { return LocalTranscriberError.cliMissing.errorDescription }
            if !localModelInstalled { return LocalTranscriberError.modelMissing.errorDescription }
            return nil
        case .cohereAPI:
            return hasAPIKey ? nil : CohereTranscribeError.missingAPIKey.errorDescription
        }
    }

    /// Short label for tooltips, e.g. T("本机 Nano", "Nano on this Mac") or "Cohere Transcribe 2.0".
    var engineLabel: String {
        switch engine {
        case .local:     return T("本机 Nano", "Nano on this Mac")
        case .cohereAPI: return "Cohere \(model.title)"
        }
    }

    private func clearSetupFailureIfResolved() {
        if failureNeedsSetup, setupProblem == nil {
            failure = nil
            failureNeedsSetup = false
        }
    }

    private func fail(_ target: String, _ message: String, needsSetup: Bool = false) {
        failure = (target, message)
        failureNeedsSetup = needsSetup
    }

    // MARK: API key

    func saveAPIKey(_ key: String) {
        keyStore.save(key)
        hasAPIKey = keyStore.read() != nil
        clearSetupFailureIfResolved()
    }

    // MARK: Local model

    func refreshLocalModel() {
        localModelInstalled = localStore.isInstalled
        clearSetupFailureIfResolved()
        warmUpLocalEngineIfReady()
    }

    /// Runs `transcribe-cli` once in the background so the first real dictation isn't slow.
    /// Called at launch, after the model is installed, and when switching to the local engine;
    /// does nothing once it has succeeded this launch, while it is running, or before setup is complete.
    func warmUpLocalEngineIfReady() {
        guard !localEngineWarmedUp, warmUpTask == nil, engine == .local,
              let cli = cliURL, localModelInstalled else { return }
        let model = localStore.fileURL
        let started = Date()
        warmUpTask = Task { [weak self] in
            let outcome: Result<Void, Error> = await Task.detached(priority: .utility) {
                do {
                    try await LocalTranscriber.warmUp(cli: cli, model: model)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            self.warmUpTask = nil
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
            switch outcome {
            case .success:
                self.localEngineWarmedUp = true
                AppLogger.shared.info("Local voice engine warmed up in \(elapsed)s", category: "voice")
            case let .failure(error):
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                AppLogger.shared.warn("Local voice engine warm-up failed after \(elapsed)s: \(message)", category: "voice")
            }
        }
    }

    func removeLocalModel() {
        localStore.remove()
        refreshLocalModel()
    }

    func downloadLocalModel() {
        guard downloader == nil, !localModelInstalled else { return }
        modelDownload = .downloading(progress: 0)
        let store = localStore
        let downloader = LocalModelDownloader(
            expectedSize: store.spec.size,
            onProgress: { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .downloading = self.modelDownload else { return }
                    self.modelDownload = .downloading(progress: progress)
                }
            },
            onFinish: { [weak self] result in
                Task { @MainActor in
                    self?.finishModelDownload(result, store: store)
                }
            }
        )
        self.downloader = downloader
        downloader.start(url: store.spec.url)
        AppLogger.shared.info("Local voice model download started", category: "voice")
    }

    func cancelModelDownload() {
        downloader?.cancel()
        downloader = nil
        modelDownload = .idle
    }

    private func finishModelDownload(_ result: Result<URL, Error>, store: LocalModelStore) {
        guard downloader != nil else {
            // Cancelled: the session may still hand back a file; drop it.
            if case let .success(file) = result { try? FileManager.default.removeItem(at: file) }
            return
        }
        downloader = nil
        switch result {
        case let .failure(error):
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            modelDownload = .failed(message)
            AppLogger.shared.warn("Local voice model download failed: \(message)", category: "voice")
        case let .success(file):
            modelDownload = .verifying
            Task { [weak self] in
                // Hashing 335 MB takes a moment; keep it off the main actor.
                let outcome = await Task.detached(priority: .utility) {
                    Result<Void, Error> { try store.install(downloadedFile: file) }
                }.value
                guard let self else { return }
                switch outcome {
                case .success:
                    self.modelDownload = .idle
                    AppLogger.shared.info("Local voice model installed", category: "voice")
                case let .failure(error):
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.modelDownload = .failed(message)
                }
                self.refreshLocalModel()
            }
        }
    }

    // MARK: Microphone permission

    func refreshPermission() {
        micPermission = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func requestMicPermission(then completion: (@MainActor (Bool) -> Void)? = nil) {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                self?.refreshPermission()
                completion?(granted)
            }
        }
    }

    static func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Recording

    func isActive(_ target: String) -> Bool { activeTarget == target }

    func failureMessage(for target: String) -> String? {
        guard let failure, failure.target == target else { return nil }
        return failure.message
    }

    /// Start recording for `target`, or stop and transcribe if it is already recording.
    /// `onText` receives the transcript on the main actor. Returns false when the engine is not set up yet.
    @discardableResult
    func toggle(target: String, onText: @escaping (String) -> Void) -> Bool {
        if activeTarget == target {
            switch phase {
            case .recording: finishRecording()
            case .transcribing, .idle: break
            }
            return true
        }
        if failure?.target == target { failure = nil }
        if let problem = setupProblem {
            fail(target, problem, needsSetup: true)
            return false
        }
        cancelCurrent()

        refreshPermission()
        switch micPermission {
        case .authorized:
            startRecording(target: target, onText: onText)
        case .notDetermined:
            requestMicPermission { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.startRecording(target: target, onText: onText)
                } else {
                    self.fail(target, T("未获得麦克风权限", "No microphone access"))
                }
            }
        default:
            fail(target, T("麦克风权限已被拒绝，请在「系统设置 › 隐私与安全性 › 麦克风」里允许 Agent Pulse", "Microphone access was denied. Allow Agent Pulse in System Settings › Privacy & Security › Microphone."))
        }
        return true
    }

    /// Drops whatever `target` is doing (its field went away), discarding any pending transcript.
    func cancel(target: String) {
        guard activeTarget == target else { return }
        cancelCurrent()
    }

    private func cancelCurrent() {
        transcribeTask?.cancel()
        transcribeTask = nil
        if let recorder {
            self.recorder = nil
            recorder.stop()
            recorder.deleteRecording()
        }
        removeRecordingFile()
        onText = nil
        activeTarget = nil
        phase = .idle
    }

    private func startRecording(target: String, onText: @escaping (String) -> Void) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-voice-\(UUID().uuidString).wav")
        do {
            let recorder = try AVAudioRecorder(url: url, settings: VoiceClip.plain)
            recorder.delegate = self
            guard recorder.record(forDuration: Self.maxRecordingSeconds) else {
                fail(target, T("无法开始录音，请检查麦克风", "Could not start recording. Check the microphone."))
                return
            }
            self.recorder = recorder
            recordingURL = url
            self.onText = onText
            activeTarget = target
            phase = .recording(startedAt: Date())
            AppLogger.shared.info("Voice recording started (target=\(target))", category: "voice")
        } catch {
            fail(target, T("无法开始录音：\(error.localizedDescription)", "Could not start recording: \(error.localizedDescription)"))
            AppLogger.shared.error("Voice recorder init failed: \(error)", category: "voice")
        }
    }

    private func finishRecording() {
        guard let recorder, let target = activeTarget, let url = recordingURL else { return }
        let duration = recorder.currentTime
        self.recorder = nil
        recorder.stop()

        guard Self.shouldTranscribe(recordedSeconds: duration) else {
            // A tap-and-release with nothing said: drop it silently.
            cancelCurrent()
            return
        }

        let job: Job
        switch makeJob(for: url) {
        case let .success(ready): job = ready
        case let .failure(problem):
            cancelCurrent()
            fail(target, problem.message, needsSetup: true)
            return
        }
        let engineName = job.engine

        phase = .transcribing
        let started = Date()
        transcribeTask = Task { [weak self] in
            do {
                let text = try await job.run()
                guard !Task.isCancelled, let self, self.activeTarget == target else { return }
                AppLogger.shared.info(
                    String(format: "Voice transcribed %.1fs audio in %.2fs (engine=%@)", duration, Date().timeIntervalSince(started), engineName),
                    category: "voice"
                )
                let deliver = self.onText
                self.cancelCurrent()
                deliver?(text)
            } catch {
                guard !Task.isCancelled, let self, self.activeTarget == target else { return }
                if (error as? URLError)?.code == .cancelled || error is CancellationError { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                AppLogger.shared.warn("Voice transcription failed (engine=\(engineName)): \(message)", category: "voice")
                self.cancelCurrent()
                self.fail(target, message)
            }
        }
    }

    struct Job {
        let engine: String
        let run: @Sendable () async throws -> String
    }
    struct SetupProblem: Error { let message: String }

    /// What transcribes `url` with the current settings, or what is still missing.
    func makeJob(for url: URL) -> Result<Job, SetupProblem> {
        let language = self.language
        switch engine {
        case .local:
            refreshLocalModel()
            guard let cli = cliURL, localModelInstalled else {
                return .failure(SetupProblem(message: setupProblem ?? LocalTranscriberError.modelMissing.errorDescription!))
            }
            let modelURL = localStore.fileURL
            return .success(Job(engine: "local") {
                try await LocalTranscriber.transcribe(cli: cli, model: modelURL, audio: url, language: language)
            })
        case .cohereAPI:
            guard let apiKey = keyStore.read() else {
                hasAPIKey = false
                return .failure(SetupProblem(message: CohereTranscribeError.missingAPIKey.errorDescription!))
            }
            let model = self.model
            return .success(Job(engine: model.rawValue) {
                try await CohereTranscribeClient.transcribe(fileURL: url, apiKey: apiKey, model: model, language: language)
            })
        }
    }

    /// `currentTime` reads 0 once the 10-minute cap stopped the recorder, so 0 means "full length", not "empty".
    static func shouldTranscribe(recordedSeconds: TimeInterval) -> Bool {
        recordedSeconds == 0 || recordedSeconds >= minRecordingSeconds
    }

    private func removeRecordingFile() {
        if let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
        }
        recordingURL = nil
    }
}

extension VoiceInputController: AVAudioRecorderDelegate {
    /// Fires when the 10-minute cap is reached (a manual stop clears `recorder` first, so it is a no-op then).
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let id = ObjectIdentifier(recorder)
        Task { @MainActor [weak self] in
            guard let self, let current = self.recorder, ObjectIdentifier(current) == id else { return }
            self.finishRecording()
        }
    }
}

// MARK: - Button

/// Mic button placed next to a text field: click to record, click again to transcribe into `text`.
struct VoiceInputButton: View {
    let target: String
    @Binding var text: String
    var showsLabel = false
    var size: CGFloat = 20
    /// Called when the engine is not set up yet so the caller can open the voice settings.
    var onNeedsSetup: () -> Void = {}
    /// Called after the transcript was inserted (e.g. to focus the field).
    var onInserted: () -> Void = {}

    @ObservedObject private var voice = VoiceInputController.shared

    var body: some View {
        let active = voice.isActive(target)
        let recordingStart: Date? = {
            if active, case let .recording(startedAt) = voice.phase { return startedAt }
            return nil
        }()
        let transcribing = active && voice.phase == .transcribing
        let failure = voice.failureMessage(for: target)

        HStack(spacing: Space.xs) {
            if let recordingStart {
                TimelineView(.periodic(from: recordingStart, by: 1)) { context in
                    Text(Self.elapsed(from: recordingStart, to: context.date))
                        .type(.micro, .semibold, design: .monospaced)
                        .foregroundColor(Nocturne.alert)
                }
            }
            Button {
                let ok = voice.toggle(target: target) { transcript in
                    text = VoiceTranscript.append(transcript, to: text)
                    onInserted()
                }
                if !ok { onNeedsSetup() }
            } label: {
                HStack(spacing: Space.xs) {
                    ZStack {
                        Circle().fill(background(recording: recordingStart != nil, failed: failure != nil))
                        if transcribing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(size / 34)
                        } else {
                            Image(systemName: icon(recording: recordingStart != nil, failed: failure != nil))
                                .font(.system(size: size * 0.48, weight: .semibold))
                                .foregroundColor(foreground(recording: recordingStart != nil, failed: failure != nil))
                        }
                    }
                    .frame(width: size, height: size)
                    .contentShape(Circle())
                    if showsLabel {
                        Text(transcribing ? T("转写中", "Transcribing") : recordingStart != nil ? T("停止", "Stop") : failure != nil ? T("重试", "Try again") : T("语音回复", "Speak"))
                            .type(.micro, .semibold)
                            .foregroundColor(recordingStart != nil ? Nocturne.alert : Nocturne.info)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(Pressable())
            .disabled(transcribing)
            .help(helpText(recording: recordingStart != nil, transcribing: transcribing, failure: failure))
            .accessibilityLabel(Text(recordingStart != nil ? T("停止录音并转写", "Stop and transcribe") : T("语音输入", "Voice input")))
        }
        .onDisappear { voice.cancel(target: target) }
    }

    private func icon(recording: Bool, failed: Bool) -> String {
        if recording { return "stop.fill" }
        if failed { return "exclamationmark" }
        return "mic.fill"
    }

    private func background(recording: Bool, failed: Bool) -> Color {
        if recording { return Nocturne.alert }
        if failed { return Nocturne.caution.opacity(0.22) }
        return Nocturne.cardHover
    }

    private func foreground(recording: Bool, failed: Bool) -> Color {
        if recording { return Nocturne.onTint }
        if failed { return Nocturne.caution }
        return Nocturne.secondary
    }

    private func helpText(recording: Bool, transcribing: Bool, failure: String?) -> String {
        if recording { return T("点击停止并转写", "Click to stop and transcribe") }
        if transcribing { return T("正在转写…", "Transcribing…") }
        if let failure { return T("\(failure)（点击重试）", "\(failure) (click to try again)") }
        return T("语音输入（\(voice.engineLabel)）", "Voice input (\(voice.engineLabel))")
    }

    static func elapsed(from start: Date, to now: Date) -> String { VoiceClip.elapsed(from: start, to: now) }
}
