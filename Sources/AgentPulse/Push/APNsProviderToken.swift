import CryptoKit
import Foundation

/// The signed token (JWT) that identifies the developer team to Apple.
///
/// Apple wants a new one at most every 20 minutes and at least every 60, so each is reused for 40.
struct APNsProviderToken: Redacted {
    static let lifetime: TimeInterval = 40 * 60

    private let credentials: APNsCredentials
    private var current: (text: String, issuedAt: Date)?

    init(credentials: APNsCredentials) {
        self.credentials = credentials
    }

    mutating func text(at now: Date) throws -> String {
        // A negative age means the clock was set back. Apple would see a token from the future.
        if let current, (0..<Self.lifetime).contains(now.timeIntervalSince(current.issuedAt)) {
            return current.text
        }
        let text = try Self.sign(credentials, at: now)
        current = (text, now)
        return text
    }

    private static func sign(_ credentials: APNsCredentials, at now: Date) throws -> String {
        func part(_ fields: [String: Any]) throws -> String {
            base64URL(try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
        }
        let header = try part(["alg": "ES256", "kid": credentials.keyID])
        let claims = try part(["iss": credentials.teamID, "iat": Int(now.timeIntervalSince1970)])
        let message = "\(header).\(claims)"
        // JWS takes the raw 64-byte signature, not the DER form (RFC 7518, section 3.4).
        let signature = try credentials.signingKey.signature(for: Data(message.utf8)).rawRepresentation
        return "\(message).\(base64URL(signature))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
