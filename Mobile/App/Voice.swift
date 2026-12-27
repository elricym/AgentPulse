import AVFoundation
import Speech
import SwiftUI

/// Records what is said and hands back the words. The Mac turns them into text. When it cannot, Apple Speech
/// reads the same recording, so nobody has to say it twice. Never sends anything to a conversation.
@MainActor @Observable final class Voice: NSObject, AVAudioRecorderDelegate {
  enum Phase: Equatable { case idle, starting, recording(Date), writing }
  private(set) var phase = Phase.idle
  /// What the last recording needs said about it.
  var note: String?
  private var recorder: AVAudioRecorder?
  private var file: URL?
  private var done: ((URL) async -> Void)?

  var recording: Bool { if case .recording = phase { true } else { false } }

  func start(_ c: Client, host: String, deliver: @escaping (String) -> Void) async throws {
    guard phase == .idle else { return }
    phase = .starting
    note = nil
    if Self.sample == nil {
      guard await AVAudioApplication.requestRecordPermission() else {
        phase = .idle
        throw Refusal(reason: T("不能录音。请在系统设置里允许 Agent Pulse 使用麦克风。",
          "Cannot record. Allow Agent Pulse to use the microphone in Settings."))
      }
    }
    // The page may have been left while the permission dialog was up.
    guard phase == .starting else { return }
    let file = URL.temporaryDirectory.appending(path: "voice-\(UUID().uuidString).m4a")
    do {
      if Self.sample == nil {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        let recorder = try AVAudioRecorder(url: file, settings: VoiceClip.compressed)
        recorder.delegate = self
        guard recorder.record(forDuration: VoiceClip.longest) else {
          throw Refusal(reason: T("无法开始录音，请检查麦克风。", "Could not start recording. Check the microphone."))
        }
        self.recorder = recorder
      }
    } catch {
      phase = .idle
      release()
      try? FileManager.default.removeItem(at: file)
      throw error
    }
    phase = .recording(.now)
    // Locking the screen would end the recording.
    UIApplication.shared.isIdleTimerDisabled = true
    done = { [weak self] file in
      do {
        guard let words = try await self?.words(in: file, c: c, host: host) else { return }
        if words.isEmpty { self?.note = Self.silence } else { deliver(words) }
      } catch { c.error = error.localizedDescription }
    }
    self.file = file
  }

  /// Stops recording and writes down what was said. Does nothing when not recording.
  func finish() {
    if phase == .starting { phase = .idle }
    guard case .recording(let since) = phase, let file, let done else { return }
    recorder?.stop()
    release()
    self.file = nil
    self.done = nil
    guard Date.now.timeIntervalSince(since) >= VoiceClip.shortest else {
      try? FileManager.default.removeItem(at: file)
      phase = .idle
      return
    }
    if let sample = Self.sample { try? FileManager.default.copyItem(at: sample, to: file) }
    phase = .writing
    Task {
      // Leaving the app right after speaking must not lose the words.
      var pass = UIBackgroundTaskIdentifier.invalid
      let end = {
        UIApplication.shared.endBackgroundTask(pass)
        pass = .invalid
      }
      pass = UIApplication.shared.beginBackgroundTask { end() }
      await done(file)
      try? FileManager.default.removeItem(at: file)
      phase = .idle
      end()
    }
  }

  private func release() {
    recorder = nil
    UIApplication.shared.isIdleTimerDisabled = false
    if Self.sample == nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
  }

  /// The longest recording ends by itself.
  nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
    Task { @MainActor in self.finish() }
  }

  private func words(in file: URL, c: Client, host: String) async throws -> String {
    var reason = T("Mac 离线", "The Mac is offline")
    if !c.offline(host) {
      do { return try await c.network.voice(host, file) } catch {
        // An older Mac app does not know about recordings and only answers with an error code.
        reason = (error as? Refusal)?.reason ?? T("Mac 没有返回结果", "The Mac did not answer")
      }
    }
    do {
      let words = try await AppleSpeech.words(in: file)
      if !words.isEmpty { note = T("\(reason)，这次用 Apple 语音转写。", "\(reason). Apple Speech wrote this one down.") }
      return words
    } catch {
      throw Refusal(reason: T("没能转写。\(reason)。Apple 语音：\(error.localizedDescription)",
        "Nothing was written down. \(reason). Apple Speech: \(error.localizedDescription)"))
    }
  }
  private static var silence: String { T("没有听到说话。", "No speech heard.") }

  /// A file that stands in for the microphone, so a test never listens to the room.
  private static var sample: URL? {
    #if DEBUG && targetEnvironment(simulator)
      ProcessInfo.processInfo.environment["PULSE_LAB_VOICE"].map { URL(filePath: $0) }
    #else
      nil
    #endif
  }
}

/// Reads a finished recording with the recognizer that comes with iOS. It may use the network.
enum AppleSpeech {
  private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<String, Error>?
    init(_ waiting: CheckedContinuation<String, Error>) { self.waiting = waiting }
    /// Only the first result counts.
    func give(_ result: Result<String, Error>) {
      lock.lock()
      defer { lock.unlock() }
      waiting?.resume(with: result)
      waiting = nil
    }
  }

  static func words(in file: URL) async throws -> String {
    // Listens in the interface language, the only hint there is about what was spoken.
    let recognizer = SFSpeechRecognizer(locale: Locale(identifier: PulseLanguage.isEnglish ? "en-US" : "zh-CN"))
    let allowed = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
    }
    guard allowed == .authorized else {
      throw Refusal(reason: T("请在系统设置里允许语音识别。", "Allow speech recognition in Settings."))
    }
    guard let recognizer, recognizer.isAvailable else { throw Refusal(reason: T("现在不可用。", "Not available right now.")) }
    let request = SFSpeechURLRecognitionRequest(url: file)
    request.shouldReportPartialResults = false
    request.addsPunctuation = true
    return try await withCheckedThrowingContinuation { continuation in
      let answer = Answer(continuation)
      let task = recognizer.recognitionTask(with: request) { result, error in
        if let result, result.isFinal {
          answer.give(.success(result.bestTranscription.formattedString))
        } else if let error {
          // 1110 is how it says that nobody spoke.
          let failure = error as NSError
          answer.give(failure.domain == "kAFAssistantErrorDomain" && failure.code == 1110 ? .success("") : .failure(error))
        }
      }
      Task {
        try? await Task.sleep(for: .seconds(40))
        answer.give(.failure(Refusal(reason: T("等待太久。", "It took too long."))))
        task.cancel()
      }
    }
  }
}
