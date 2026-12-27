import Foundation

final class EventIngestor {
    let baseDirectory: URL
    let sessionsDirectory: URL

    private var fileDescriptor: Int32 = -1
    private var dispatchSource: DispatchSourceFileSystemObject?
    private let queue = DispatchQueue(label: "com.agentpulse.ingestor", qos: .userInitiated)
    private let onChange: () -> Void

    init(baseDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true),
         onChange: @escaping () -> Void = {}) {
        self.baseDirectory = baseDirectory
        self.sessionsDirectory = baseDirectory.appendingPathComponent("sessions", isDirectory: true)
        self.onChange = onChange
        ensureDirectories()
    }

    deinit {
        stopWatching()
    }

    func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
    }

    func startWatching() {
        stopWatching()
        ensureDirectories()

        let fd = open(sessionsDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        fileDescriptor = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.onChange()
        }
        source.setCancelHandler { [weak self] in
            if let fd = self?.fileDescriptor, fd >= 0 {
                close(fd)
                self?.fileDescriptor = -1
            }
        }
        dispatchSource = source
        source.resume()
    }

    func stopWatching() {
        dispatchSource?.cancel()
        dispatchSource = nil
    }

    func loadAllPayloads() -> [HookSessionPayload] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        var payloads: [HookSessionPayload] = []

        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            if let payload = try? decoder.decode(HookSessionPayload.self, from: data) {
                if payload.isAppGenerated {
                    // Written by an older hook script before it learned to skip these turns.
                    try? fm.removeItem(at: url)
                    continue
                }
                payloads.append(payload)
            }
        }
        return payloads
    }

    func removeSessionFile(for sessionID: String) {
        let safeName = Self.sanitizedFileName(for: sessionID)
        let url = sessionsDirectory.appendingPathComponent("\(safeName).json")
        try? FileManager.default.removeItem(at: url)

        // Also scan in case filename used another normalization
        if let urls = try? FileManager.default.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: nil) {
            let decoder = JSONDecoder()
            for file in urls where file.pathExtension == "json" {
                if let data = try? Data(contentsOf: file),
                   let payload = try? decoder.decode(HookSessionPayload.self, from: data),
                   payload.id == sessionID {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    func clearFinishedFiles(matching ids: Set<String>) {
        for id in ids {
            removeSessionFile(for: id)
        }
    }

    static func sanitizedFileName(for raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.map(String.init).joined()
    }
}
