import AVFoundation
import Foundation

enum PhoneVoiceError: LocalizedError, Equatable {
    case notReady(String)
    case unreadable
    case tooSlow

    var errorDescription: String? {
        switch self {
        case let .notReady(reason): return reason
        case .unreadable: return T("Mac 读不了这段录音", "The Mac could not read the recording")
        case .tooSlow: return T("Mac 转写超时", "The Mac took too long")
        }
    }
}

extension VoiceInputController {
    /// Turns a recording from the phone into text with the engine and language chosen on this Mac.
    /// Leaves the Mac's own recording alone. The phone waits, so this gives up well before the phone does.
    /// Returns an empty string when nothing was said.
    func transcribe(phoneClip clip: Data, within limit: TimeInterval = 25) async throws -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-phone-voice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("speech.wav")
        let job: Job
        switch makeJob(for: wav) {
        case let .success(ready): job = ready
        case let .failure(problem): throw PhoneVoiceError.notReady(problem.message)
        }
        let started = Date()
        do {
            let seconds = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return try PhoneClip.unpack(clip, in: folder, to: wav)
            }.value
            let text = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await job.run() }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                    throw PhoneVoiceError.tooSlow
                }
                defer { group.cancelAll() }
                return try await group.next() ?? ""
            }
            AppLogger.shared.info(
                String(format: "Phone voice transcribed %.1fs audio in %.2fs (engine=%@)", seconds, Date().timeIntervalSince(started), job.engine),
                category: "voice"
            )
            return text
        } catch LocalTranscriberError.emptyTranscript {
            return ""
        } catch CohereTranscribeError.emptyTranscript {
            return ""
        }
    }
}

enum PhoneClip {
    /// Writes the recording as the WAV both engines take, and returns its length in seconds.
    static func unpack(_ clip: Data, in folder: URL, to wav: URL) throws -> TimeInterval {
        let packed = folder.appendingPathComponent("speech.m4a")
        try clip.write(to: packed)
        guard let source = try? AVAudioFile(forReading: packed) else { throw PhoneVoiceError.unreadable }
        let format = source.processingFormat
        let seconds = Double(source.length) / format.sampleRate
        // A small file can hold hours of silence. The phone never records longer than its own limit.
        guard format.sampleRate == VoiceClip.sampleRate, format.channelCount == 1, seconds > 0, seconds < VoiceClip.longest + 10,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { throw PhoneVoiceError.unreadable }
        let target = try AVAudioFile(forWriting: wav, settings: VoiceClip.plain, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        while source.framePosition < source.length {
            try source.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try target.write(from: buffer)
        }
        return seconds
    }
}
