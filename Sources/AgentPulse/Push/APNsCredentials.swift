import CryptoKit
import Foundation

/// Hides a value from string interpolation, `print` and `dump`, so it cannot reach a log by accident.
protocol Redacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension Redacted {
    var description: String { "<redacted>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// A build signed for development only gets device tokens for the sandbox server.
enum APNsEnvironment: String, Codable, Sendable {
    case development
    case production

    var host: String {
        switch self {
        case .development: return "api.sandbox.push.apple.com"
        case .production:  return "api.push.apple.com"
        }
    }
}

/// What the Mac needs to send pushes with the user's own Apple developer key. Always valid once created.
struct APNsCredentials: Codable, Sendable, Redacted {
    enum Problem: Error, Equatable {
        case privateKey, keyID, teamID, bundleID
    }

    let signingKey: P256.Signing.PrivateKey
    let keyID: String
    let teamID: String
    let bundleID: String
    let environment: APNsEnvironment

    /// `privateKey` is the text of the `.p8` file.
    init(privateKey: String, keyID: String, teamID: String, bundleID: String, environment: APNsEnvironment) throws {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed(privateKey)) else { throw Problem.privateKey }
        signingKey = key
        self.keyID = trimmed(keyID)
        self.teamID = trimmed(teamID)
        self.bundleID = trimmed(bundleID)
        self.environment = environment

        guard Self.isAppleID(self.keyID) else { throw Problem.keyID }
        guard Self.isAppleID(self.teamID) else { throw Problem.teamID }
        guard self.bundleID.range(of: "\\A[A-Za-z0-9.-]+\\z", options: .regularExpression) != nil else { throw Problem.bundleID }
    }

    /// Changes when any setting does. It is a hash of the public key and IDs, so it gives away no secret.
    var fingerprint: String {
        let fields = [signingKey.publicKey.rawRepresentation.base64EncodedString(), keyID, teamID, bundleID, environment.rawValue]
        return SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Apple documents both the Key ID and the Team ID as 10 characters.
    private static func isAppleID(_ text: String) -> Bool {
        text.range(of: "\\A[A-Z0-9]{10}\\z", options: .regularExpression) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case privateKey, keyID, teamID, bundleID, environment
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            privateKey: values.decode(String.self, forKey: .privateKey),
            keyID: values.decode(String.self, forKey: .keyID),
            teamID: values.decode(String.self, forKey: .teamID),
            bundleID: values.decode(String.self, forKey: .bundleID),
            environment: values.decode(APNsEnvironment.self, forKey: .environment)
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(signingKey.pemRepresentation, forKey: .privateKey)
        try values.encode(keyID, forKey: .keyID)
        try values.encode(teamID, forKey: .teamID)
        try values.encode(bundleID, forKey: .bundleID)
        try values.encode(environment, forKey: .environment)
    }
}

/// Keeps the credentials in one owner-only (0600) file, like `CohereAPIKeyStore` and for the same reason:
/// each rebuild changes the ad-hoc signature, so a Keychain item would prompt for access again.
struct APNsCredentialStore {
    enum Problem: Error, Equatable {
        /// Someone other than the owner can read or change the file, so the key may have leaked.
        case openToOthers
        case unreadable
        case notSaved
    }

    let url: URL

    static let standard = APNsCredentialStore(
        url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
            .appendingPathComponent("apns.json")
    )

    /// Returns nil when push is not set up.
    func read() throws -> APNsCredentials? {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path) else { return nil }
        // attributesOfItem does not follow links, so check the file that is actually read.
        let path = url.resolvingSymlinksInPath().path
        guard let mode = (try? files.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber else {
            throw Problem.unreadable
        }
        guard mode.intValue & 0o077 == 0 else { throw Problem.openToOthers }
        guard let data = files.contents(atPath: path) else { throw Problem.unreadable }
        // The decoder's own error can quote the file, so it is not passed on.
        do { return try JSONDecoder().decode(APNsCredentials.self, from: data) } catch let problem as APNsCredentials.Problem {
            throw problem
        } catch {
            throw Problem.unreadable
        }
    }

    /// Writes a new owner-only file and moves it into place, so the key is never readable by others,
    /// even when it replaces a file with looser permissions.
    func save(_ credentials: APNsCredentials) throws {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(credentials) else { throw Problem.notSaved }

        let draft = folder.appendingPathComponent(".apns-\(UUID().uuidString)")
        let descriptor = open(draft.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Problem.notSaved }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            guard rename(draft.path, url.path) == 0 else { throw Problem.notSaved }
        } catch {
            unlink(draft.path)
            throw Problem.notSaved
        }
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
