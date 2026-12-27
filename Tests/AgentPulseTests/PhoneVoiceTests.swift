import AVFoundation
import Foundation
import Testing
@testable import AgentPulse

/// A tone recorded the way the phone does it.
private func clip(seconds: Double, rate: Double = VoiceClip.sampleRate) throws -> Data {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-clip-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    var settings = VoiceClip.compressed
    settings[AVSampleRateKey] = rate
    // Closing the file finishes it.
    try autoreleasepool {
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = sinf(Float(i) * 0.1) * 0.3 }
        try file.write(from: buffer)
    }
    return try Data(contentsOf: url)
}

@MainActor
@Suite("Phone recordings")
struct PhoneVoiceTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-phone-tests-\(UUID().uuidString)")
    private let suiteName = "agentpulse.tests.phone.\(UUID().uuidString)"

    /// A controller with a stand-in for transcribe-cli, or without its model.
    private func withVoice(_ body: String, installed: Bool = true, _ check: (VoiceInputController, URL) async throws -> Void) async throws {
        let (cli, cliDir) = try fakeCLI(body)
        let spec = LocalModelSpec(displayName: "tiny", fileName: "tiny.gguf", url: URL(string: "https://example.invalid/t")!, sha256: "", size: 3)
        let store = LocalModelStore(directory: dir, spec: spec)
        if installed {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("abc".utf8).write(to: store.fileURL)
        }
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cliDir)
        }
        let voice = VoiceInputController(keyStore: CohereAPIKeyStore(url: dir.appendingPathComponent("key")), localStore: store, cliURL: cli, defaults: defaults)
        try await check(voice, cliDir)
    }

    private func request(_ audio: Data?) throws -> MobileBridge.Request {
        var fields = ["Action": "voice", "ID": "", "Text": "", "Option": ""]
        fields["Audio"] = audio?.base64EncodedString()
        return try JSONDecoder().decode(MobileBridge.Request.self, from: JSONEncoder().encode(fields))
    }

    @Test func usesTheMacEngineAndLanguageAndKeepsNoRecording() async throws {
        // The warm-up run shares the stand-in, so only a run longer than a second counts.
        let body = #"for a; do :; done; if [ "$(stat -f %z "$a")" -gt 40000 ]; then echo "$@" > "$(dirname "$0")/phone.txt"; cp "$a" "$(dirname "$0")/heard.wav"; echo " 用 Codex 跑测试 " > "$out"; fi"#
        try await withVoice(body) { voice, cliDir in
            voice.language = .en
            let answer = await MobileBridge.transcribe(try request(clip(seconds: 2)), with: voice)
            #expect(answer.Error == "")
            #expect(answer.Text == "用 Codex 跑测试")
            let arguments = try String(contentsOf: cliDir.appendingPathComponent("phone.txt"), encoding: .utf8).split(separator: " ").map(String.init)
            #expect(arguments.contains("en"))
            let wav = try AVAudioFile(forReading: cliDir.appendingPathComponent("heard.wav"))
            #expect(wav.fileFormat.sampleRate == 16_000)
            #expect(wav.fileFormat.channelCount == 1)
            #expect(wav.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int == 16)
            #expect(abs(Double(wav.length) / 16_000 - 2) < 0.2)
            let audio = try #require(arguments.last?.trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: audio).deletingLastPathComponent().path))
            // The Mac's own microphone buttons do not change.
            #expect(voice.phase == .idle)
            #expect(voice.failure == nil)
        }
    }

    @Test func silenceIsAnAnswerAndNotAFailure() async throws {
        try await withVoice(#": > "$out""#) { voice, _ in
            let answer = await MobileBridge.transcribe(try request(clip(seconds: 1)), with: voice)
            #expect(answer.Error == "")
            #expect(answer.Text == "")
        }
    }

    @Test func saysWhyItCannotTranscribe() async throws {
        try await withVoice("exit 0", installed: false) { voice, _ in
            let answer = await MobileBridge.transcribe(try request(clip(seconds: 1)), with: voice)
            #expect(answer.Error == LocalTranscriberError.modelMissing.errorDescription)
            #expect(answer.Text == nil)
            #expect(voice.failure == nil)
        }
    }

    @Test func refusesWhatThePhoneNeverSends() async throws {
        try await withVoice(#"echo no > "$out""#) { voice, _ in
            for audio in [nil, Data(), Data("not audio".utf8), try clip(seconds: 1, rate: 44_100), try clip(seconds: 140)] {
                let answer = await MobileBridge.transcribe(try request(audio), with: voice)
                #expect(answer.Error == PhoneVoiceError.unreadable.errorDescription)
            }
        }
    }

    @Test func givesUpBeforeThePhoneDoes() async throws {
        try await withVoice("exec sleep 20") { voice, _ in
            let started = Date()
            await #expect(throws: PhoneVoiceError.tooSlow) { try await voice.transcribe(phoneClip: try clip(seconds: 1), within: 0.5) }
            #expect(Date().timeIntervalSince(started) < 5)
        }
    }

    @Test func twoMinutesFitTheReceiverLimit() throws {
        #expect(try clip(seconds: VoiceClip.longest).count < 1 << 20)
    }
}
