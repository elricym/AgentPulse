import AVFoundation

/// How speech is recorded. The phone sends a compressed file, and the engines on the Mac read a plain one.
enum VoiceClip {
    static let sampleRate = 16_000.0
    /// The phone stops by itself after this many seconds.
    static let longest: TimeInterval = 120
    /// Shorter than this is an accidental tap.
    static let shortest: TimeInterval = 0.4

    /// AAC. Two minutes is about half a megabyte.
    static var compressed: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
    }
    /// 16-bit WAV, 32 KB a second.
    static var plain: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    }

    /// "0:07" since recording started.
    static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

enum VoiceTranscript {
    /// Appends a transcript to existing text, adding a space only between two Latin words / numbers.
    static func append(_ addition: String, to existing: String) -> String {
        guard let last = existing.last, !last.isWhitespace else { return existing + addition }
        let needsSpace = isLatinWordChar(last) && (addition.first.map(isLatinWordChar) ?? false)
        return existing + (needsSpace ? " " : "") + addition
    }

    private static func isLatinWordChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber)
    }
}
