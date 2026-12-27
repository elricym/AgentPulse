import Foundation
import Testing
@testable import AgentPulse

// MARK: - Request building

@Suite("CohereTranscribeClient.makeRequest")
struct CohereRequestTests {
    private let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0xFF, 0x10])

    private func build(model: CohereTranscribeModel = .nano, language: VoiceLanguage = .zh) -> (URLRequest, Data) {
        CohereTranscribeClient.makeRequest(audio: audio, apiKey: "test-key", model: model, language: language, boundary: "B0UNDARY")
    }

    @Test func targetsTranscriptionsEndpointWithAuthHeaders() {
        let (request, _) = build()
        #expect(request.url?.absoluteString == "https://api.cohere.com/v2/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=B0UNDARY")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    }

    @Test func bodyCarriesModelLanguageAndFileParts() throws {
        let (_, body) = build(model: .full, language: .en)
        let parts = try multipartParts(body, boundary: "B0UNDARY")
        #expect(parts.count == 3)

        #expect(parts[0].headers == ["Content-Disposition: form-data; name=\"model\""])
        #expect(parts[0].body == Data("cohere-transcribe-2.0".utf8))

        #expect(parts[1].headers == ["Content-Disposition: form-data; name=\"language\""])
        #expect(parts[1].body == Data("en".utf8))

        #expect(parts[2].headers == [
            "Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"",
            "Content-Type: audio/wav",
        ])
        #expect(parts[2].body == audio)
    }

    @Test func bodyEndsWithClosingBoundary() {
        let (_, body) = build()
        #expect(String(decoding: body.suffix(16), as: UTF8.self) == "\r\n--B0UNDARY--\r\n")
    }

    @Test(arguments: [
        (CohereTranscribeModel.nano, "cohere-transcribe-2.0-nano"),
        (CohereTranscribeModel.full, "cohere-transcribe-2.0"),
    ])
    func modelIDsMatchCohereAPI(model: CohereTranscribeModel, expected: String) throws {
        let (_, body) = build(model: model)
        let parts = try multipartParts(body, boundary: "B0UNDARY")
        #expect(parts[0].body == Data(expected.utf8))
    }

    @Test(arguments: [(VoiceLanguage.zh, "zh"), (.en, "en"), (.auto, "auto")])
    func languageCodes(language: VoiceLanguage, expected: String) throws {
        let (_, body) = build(language: language)
        let parts = try multipartParts(body, boundary: "B0UNDARY")
        #expect(parts[1].body == Data(expected.utf8))
    }

    @Test func defaultBoundaryIsUniquePerRequest() {
        let (a, _) = CohereTranscribeClient.makeRequest(audio: audio, apiKey: "k", model: .nano, language: .zh)
        let (b, _) = CohereTranscribeClient.makeRequest(audio: audio, apiKey: "k", model: .nano, language: .zh)
        #expect(a.value(forHTTPHeaderField: "Content-Type") != b.value(forHTTPHeaderField: "Content-Type"))
    }
}

// MARK: - Response parsing

@Suite("CohereTranscribeClient.parseResponse")
struct CohereResponseTests {
    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    @Test func returnsTrimmedText() throws {
        let text = try CohereTranscribeClient.parseResponse(data: json(["text": "  让 Codex review 一下\n"]), statusCode: 200)
        #expect(text == "让 Codex review 一下")
    }

    @Test func blankTextIsEmptyTranscript() {
        #expect(throws: CohereTranscribeError.emptyTranscript) {
            try CohereTranscribeClient.parseResponse(data: json(["text": "  \n "]), statusCode: 200)
        }
    }

    @Test func missingTextIsInvalidResponse() {
        #expect(throws: CohereTranscribeError.invalidResponse) {
            try CohereTranscribeClient.parseResponse(data: json(["transcript": "hi"]), statusCode: 200)
        }
        #expect(throws: CohereTranscribeError.invalidResponse) {
            try CohereTranscribeClient.parseResponse(data: Data("not json".utf8), statusCode: 200)
        }
    }

    @Test func errorStatusUsesMessageField() {
        #expect(throws: CohereTranscribeError.http(status: 422, message: "invalid language")) {
            try CohereTranscribeClient.parseResponse(data: json(["message": "invalid language", "id": "x"]), statusCode: 422)
        }
    }

    @Test func errorStatusFallsBackToRawBody() {
        #expect(throws: CohereTranscribeError.http(status: 502, message: "Bad Gateway")) {
            try CohereTranscribeClient.parseResponse(data: Data(" Bad Gateway \n".utf8), statusCode: 502)
        }
        #expect(throws: CohereTranscribeError.http(status: 500, message: nil)) {
            try CohereTranscribeClient.parseResponse(data: Data(), statusCode: 500)
        }
    }

    @Test func rawErrorBodyIsCappedAt200Characters() throws {
        let long = String(repeating: "x", count: 500)
        do {
            _ = try CohereTranscribeClient.parseResponse(data: Data(long.utf8), statusCode: 503)
            Issue.record("expected an error")
        } catch let CohereTranscribeError.http(status, message) {
            #expect(status == 503)
            #expect(message?.count == 200)
        }
    }

    @Test func errorStatusIgnoresTextField() {
        #expect(throws: CohereTranscribeError.http(status: 401, message: "invalid api token")) {
            try CohereTranscribeClient.parseResponse(data: json(["text": "hi", "message": "invalid api token"]), statusCode: 401)
        }
    }
}

// MARK: - Error messages

@Suite("CohereTranscribeError descriptions")
struct CohereErrorDescriptionTests {
    @Test(arguments: [401, 498])
    func invalidKey(status: Int) {
        #expect(CohereTranscribeError.http(status: status, message: "x").errorDescription == "Cohere API Key 无效（\(status)）")
    }

    @Test func rateLimitMentionsTrialQuota() {
        let text = CohereTranscribeError.http(status: 429, message: nil).errorDescription ?? ""
        #expect(text.contains("限流"))
        #expect(text.contains("20 次/分钟"))
        #expect(text.contains("1000 次/月"))
    }

    @Test func otherStatusesIncludeServerMessage() {
        #expect(CohereTranscribeError.http(status: 500, message: "boom").errorDescription == "Cohere 转写失败（500）：boom")
        #expect(CohereTranscribeError.http(status: 500, message: nil).errorDescription == "Cohere 转写失败（500）")
    }

    @Test func localCases() {
        #expect(CohereTranscribeError.missingAPIKey.errorDescription == "未配置 Cohere API Key")
        #expect(CohereTranscribeError.emptyTranscript.errorDescription == "没有识别到语音")
        #expect(CohereTranscribeError.invalidResponse.errorDescription == "Cohere 返回了无法解析的结果")
    }
}

// MARK: - transcribe() over a stubbed URLSession

@Suite("CohereTranscribeClient.transcribe", .serialized)
struct CohereTranscribeNetworkTests {
    private func audioFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-test-\(UUID().uuidString).wav")
        try Data([1, 2, 3, 4]).write(to: url)
        return url
    }

    @Test func successReturnsTranscriptAndSendsHeaders() async throws {
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        StubURLProtocol.respond(status: 200, body: Data(#"{"text":" 你好 "}"#.utf8))

        let text = try await CohereTranscribeClient.transcribe(
            fileURL: file, apiKey: "secret", model: .nano, language: .zh, session: StubURLProtocol.session()
        )

        #expect(text == "你好")
        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.url == CohereTranscribeClient.endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    }

    @Test func rateLimitedResponseThrows() async throws {
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        StubURLProtocol.respond(status: 429, body: Data(#"{"message":"too many requests"}"#.utf8))

        await #expect(throws: CohereTranscribeError.http(status: 429, message: "too many requests")) {
            try await CohereTranscribeClient.transcribe(
                fileURL: file, apiKey: "secret", model: .full, language: .en, session: StubURLProtocol.session()
            )
        }
    }

    @Test func missingAudioFileThrowsBeforeNetwork() async {
        StubURLProtocol.respond(status: 200, body: Data(#"{"text":"x"}"#.utf8))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).wav")

        await #expect(throws: (any Error).self) {
            try await CohereTranscribeClient.transcribe(
                fileURL: missing, apiKey: "secret", model: .nano, language: .zh, session: StubURLProtocol.session()
            )
        }
        #expect(StubURLProtocol.lastRequest == nil)
    }
}

// MARK: - API key store

@Suite("CohereAPIKeyStore")
struct CohereAPIKeyStoreTests {
    private func makeStore() -> (CohereAPIKeyStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-keystore-\(UUID().uuidString)")
        return (CohereAPIKeyStore(url: dir.appendingPathComponent("nested/cohere-api-key")), dir)
    }

    @Test func missingFileReadsNil() {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(store.read() == nil)
    }

    @Test func savesTrimmedKeyWithOwnerOnlyPermissions() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        store.save("  abc123 \n")

        #expect(store.read() == "abc123")
        #expect(try String(contentsOf: store.url, encoding: .utf8) == "abc123")
        let attrs = try FileManager.default.attributesOfItem(atPath: store.url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func overwriteReplacesKeyAndKeepsPermissions() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        store.save("first")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
        store.save("second")

        #expect(store.read() == "second")
        let attrs = try FileManager.default.attributesOfItem(atPath: store.url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func emptyKeyDeletesFile() {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        store.save("abc")
        store.save("   ")

        #expect(store.read() == nil)
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test func whitespaceOnlyFileReadsNil() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(" \n\t".utf8).write(to: store.url)

        #expect(store.read() == nil)
    }
}

// MARK: - Controller

@MainActor
@Suite("VoiceInputController")
struct VoiceInputControllerTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-voice-\(UUID().uuidString)")
    private let suiteName = "agentpulse.tests.\(UUID().uuidString)"

    /// Defaults to the API engine; the local engine has its own suite in LocalTranscriberTests.
    private func makeController(apiKey: String? = nil, engine: VoiceEngine = .cohereAPI) -> (VoiceInputController, UserDefaults) {
        let store = CohereAPIKeyStore(url: dir.appendingPathComponent("cohere-api-key"))
        if let apiKey { store.save(apiKey) }
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(engine.rawValue, forKey: VoiceInputController.engineKey)
        return (VoiceInputController(keyStore: store, localStore: localStore, cliURL: nil, defaults: defaults), defaults)
    }

    private var localStore: LocalModelStore {
        LocalModelStore(directory: dir.appendingPathComponent("models"), spec: .nanoQ4)
    }

    private func cleanUp(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func defaultsToNanoAndChinese() {
        let (voice, defaults) = makeController()
        defer { cleanUp(defaults) }
        #expect(voice.model == .nano)
        #expect(voice.language == .zh)
        #expect(voice.phase == .idle)
        #expect(voice.activeTarget == nil)
    }

    @Test func persistsModelAndLanguage() {
        let (voice, defaults) = makeController()
        defer { cleanUp(defaults) }

        voice.model = .full
        voice.language = .auto

        #expect(defaults.string(forKey: VoiceInputController.modelKey) == "cohere-transcribe-2.0")
        #expect(defaults.string(forKey: VoiceInputController.languageKey) == "auto")
        let reloaded = VoiceInputController(keyStore: voice.keyStore, localStore: localStore, cliURL: nil, defaults: defaults)
        #expect(reloaded.model == .full)
        #expect(reloaded.language == .auto)
    }

    @Test func unknownStoredValuesFallBackToDefaults() {
        let (_, defaults) = makeController()
        defer { cleanUp(defaults) }
        defaults.set("whisper-1", forKey: VoiceInputController.modelKey)
        defaults.set("xx", forKey: VoiceInputController.languageKey)
        defaults.set("cloud", forKey: VoiceInputController.engineKey)

        let voice = VoiceInputController(
            keyStore: CohereAPIKeyStore(url: dir.appendingPathComponent("k")), localStore: localStore, cliURL: nil, defaults: defaults
        )
        #expect(voice.engine == .local)
        #expect(voice.model == .nano)
        #expect(voice.language == .zh)
    }

    @Test func hasAPIKeyReflectsStore() {
        let (voice, defaults) = makeController(apiKey: "abc")
        defer { cleanUp(defaults) }
        #expect(voice.hasAPIKey)
    }

    @Test func toggleWithoutKeyFailsOnlyForThatTarget() {
        let (voice, defaults) = makeController()
        defer { cleanUp(defaults) }
        var delivered: String?

        let ok = voice.toggle(target: "master") { delivered = $0 }

        #expect(ok == false)
        #expect(voice.phase == .idle)
        #expect(voice.activeTarget == nil)
        #expect(voice.failureMessage(for: "master") == "未配置 Cohere API Key")
        #expect(voice.failureMessage(for: "peek:1") == nil)
        #expect(delivered == nil)
    }

    @Test func savingKeyClearsMissingKeyFailure() {
        let (voice, defaults) = makeController()
        defer { cleanUp(defaults) }
        voice.toggle(target: "master") { _ in }
        #expect(voice.failureMessage(for: "master") != nil)

        voice.saveAPIKey("  new-key ")

        #expect(voice.hasAPIKey)
        #expect(voice.keyStore.read() == "new-key")
        #expect(voice.failureMessage(for: "master") == nil)
    }

    @Test func clearingKeyTurnsHasAPIKeyOff() {
        let (voice, defaults) = makeController(apiKey: "abc")
        defer { cleanUp(defaults) }

        voice.saveAPIKey("")

        #expect(!voice.hasAPIKey)
        #expect(voice.keyStore.read() == nil)
    }

    @Test func cancelForIdleTargetIsNoOp() {
        let (voice, defaults) = makeController()
        defer { cleanUp(defaults) }
        voice.toggle(target: "master") { _ in }

        voice.cancel(target: "peek:1")
        voice.cancel(target: "master")

        #expect(voice.phase == .idle)
        // Cancel only drops in-flight work; the failure badge stays until the button is pressed again.
        #expect(voice.failureMessage(for: "master") != nil)
    }

    @Test(arguments: [
        (0.0, true),     // recorder hit the 10-minute cap and reset currentTime
        (0.1, false),    // accidental tap
        (0.39, false),
        (0.4, true),
        (5.0, true),
    ])
    func shortTapsAreNotTranscribed(seconds: TimeInterval, expected: Bool) {
        #expect(VoiceInputController.shouldTranscribe(recordedSeconds: seconds) == expected)
    }

    @Test func maxRecordingFitsCohereUploadLimit() {
        // 16 kHz × 16-bit × mono = 32 000 bytes/s plus a 44-byte WAV header; Cohere accepts up to 25 MB.
        let bytes = VoiceInputController.maxRecordingSeconds * 32_000 + 44
        #expect(bytes < 25 * 1024 * 1024)
    }
}

// MARK: - Transcript merging / labels

@Suite("VoiceTranscript.append")
struct VoiceTranscriptTests {
    @Test(arguments: [
        ("", "你好", "你好"),
        ("帮我", "看一下", "帮我看一下"),
        ("run", "tests", "run tests"),
        ("version 2", "0", "version 2 0"),
        ("让 Codex", "review 一下", "让 Codex review 一下"),
        ("好的，", "continue", "好的，continue"),
        ("hello ", "world", "hello world"),
        ("line\n", "next", "line\nnext"),
        ("ok.", "Next", "ok.Next"),
        ("abc", "", "abc"),
        ("中文", "English", "中文English"),
        ("English", "中文", "English中文"),
    ])
    func append(existing: String, addition: String, expected: String) {
        #expect(VoiceTranscript.append(addition, to: existing) == expected)
    }
}

@Suite("VoiceInputButton.elapsed")
struct ElapsedLabelTests {
    @Test(arguments: [(0.0, "0:00"), (5.9, "0:05"), (65, "1:05"), (600, "10:00"), (-3, "0:00")])
    func formatsMinutesAndSeconds(seconds: TimeInterval, expected: String) {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        #expect(VoiceInputButton.elapsed(from: start, to: start.addingTimeInterval(seconds)) == expected)
    }
}

// MARK: - Helpers

struct MultipartPart: Equatable {
    var headers: [String]
    var body: Data
}

struct MultipartParseError: Error {}

/// Minimal multipart/form-data parser for asserting on request bodies.
func multipartParts(_ data: Data, boundary: String) throws -> [MultipartPart] {
    let delimiter = Data("--\(boundary)".utf8)
    let crlf = Data("\r\n".utf8)
    let headerEnd = Data("\r\n\r\n".utf8)

    var parts: [MultipartPart] = []
    var cursor = data.startIndex
    guard let first = data.range(of: delimiter, in: cursor..<data.endIndex), first.lowerBound == data.startIndex else {
        throw MultipartParseError()
    }
    cursor = first.upperBound
    while true {
        if data[cursor...].starts(with: Data("--".utf8)) { break } // closing delimiter
        guard data[cursor...].starts(with: crlf) else { throw MultipartParseError() }
        cursor += crlf.count
        guard let headersRange = data.range(of: headerEnd, in: cursor..<data.endIndex) else { throw MultipartParseError() }
        let headers = String(decoding: data[cursor..<headersRange.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let bodyStart = headersRange.upperBound
        guard let next = data.range(of: crlf + delimiter, in: bodyStart..<data.endIndex) else { throw MultipartParseError() }
        parts.append(MultipartPart(headers: headers, body: Data(data[bodyStart..<next.lowerBound])))
        cursor = next.upperBound
    }
    return parts
}

/// URLProtocol stub returning a canned response and recording the last request.
final class StubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status = 200
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static var _lastRequest: URLRequest?

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return _lastRequest
    }

    static func respond(status: Int, body: Data) {
        lock.lock(); defer { lock.unlock() }
        self.status = status
        self.body = body
        _lastRequest = nil
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._lastRequest = request
        let status = Self.status
        let body = Self.body
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
