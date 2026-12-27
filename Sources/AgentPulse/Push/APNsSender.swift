import Foundation

/// The address Apple gave one app install, as hex. Apple does not fix its length.
struct APNsDeviceToken: Hashable, Sendable, Redacted {
    let hex: String

    init?(hex: String) {
        guard hex.count.isMultiple(of: 2), hex.range(of: "\\A[0-9A-Fa-f]+\\z", options: .regularExpression) != nil else { return nil }
        self.hex = hex.lowercased()
    }
}

/// What is known after one attempt. The text is a short code that is safe to log.
enum PushOutcome: Equatable, Sendable {
    /// Apple took the notification. It does not say whether the phone showed it.
    case accepted(apnsID: UUID)
    /// Stop using this device token until the phone registers again. `since` is when Apple saw it stop working.
    case deviceTokenInvalid(String, since: Date?)
    /// Every push will fail until a setting, or this code, is fixed.
    case misconfigured(String)
    case rateLimited(String)
    /// The connection was never made, so trying again later cannot send it twice.
    case notSent(String)
    /// Apple may or may not have it. Do not send it again automatically.
    case unknown(String)
}

struct APNsReply: Sendable {
    let status: Int
    let body: Data
}

/// Requests carry the device token in the URL and the provider token in a header, so neither they nor a raw
/// `URLError`, which quotes the URL, may be logged.
protocol APNsTransport: Sendable {
    func send(_ request: URLRequest) async throws -> APNsReply
}

/// URLSession negotiates HTTP/2, which Apple requires, and keeps the connection open between pushes.
final class URLSessionAPNsTransport: APNsTransport {
    private let session: URLSession

    init() {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 30
        settings.tlsMinimumSupportedProtocolVersion = .TLSv12
        session = URLSession(configuration: settings)
    }

    deinit { session.finishTasksAndInvalidate() }

    func send(_ request: URLRequest) async throws -> APNsReply {
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return APNsReply(status: http.statusCode, body: body)
    }
}

/// Sends notices straight from this Mac to Apple.
///
/// Create a new sender, with its own transport, when the credentials change: Apple ties a connection to the
/// first key it sees there.
actor APNsSender {
    /// A notice that waited this long is no longer worth showing. First guess, to be tuned on a real phone.
    static let expiry: TimeInterval = 4 * 60 * 60

    private let credentials: APNsCredentials
    private let transport: any APNsTransport
    private let now: @Sendable () -> Date
    private var providerToken: APNsProviderToken

    init(credentials: APNsCredentials, transport: any APNsTransport = URLSessionAPNsTransport(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.credentials = credentials
        self.transport = transport
        self.now = now
        providerToken = APNsProviderToken(credentials: credentials)
    }

    /// Makes one attempt and never repeats it.
    func send(_ notice: PushNotice, to device: APNsDeviceToken) async -> PushOutcome {
        let id = UUID()
        let request: URLRequest
        do { request = try makeRequest(notice, to: device, id: id) } catch { return .misconfigured("SigningFailed") }
        do {
            return Self.outcome(of: try await transport.send(request), id: id)
        } catch {
            return Self.outcome(of: error)
        }
    }

    private func makeRequest(_ notice: PushNotice, to device: APNsDeviceToken, id: UUID) throws -> URLRequest {
        let time = now()
        var request = URLRequest(url: URL(string: "https://\(credentials.environment.host)/3/device/\(device.hex)")!)
        request.httpMethod = "POST"
        request.httpBody = notice.payload
        let (type, priority) = switch notice.kind {
        case .alert: ("alert", "10")
        // Apple rejects a background push with priority 10.
        case .withdrawal: ("background", "5")
        }
        let headers = [
            "authorization": "bearer \(try providerToken.text(at: time))",
            "content-type": "application/json",
            "apns-id": id.uuidString.lowercased(),
            "apns-topic": credentials.bundleID,
            "apns-push-type": type,
            "apns-priority": priority,
            "apns-expiration": String(Int(time.addingTimeInterval(Self.expiry).timeIntervalSince1970)),
            // The same for an alert and its withdrawal, so Apple can replace an alert it has not delivered yet.
            "apns-collapse-id": notice.id.text,
        ]
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    // MARK: - Reading the result

    private static func outcome(of reply: APNsReply, id: UUID) -> PushOutcome {
        if reply.status == 200 { return .accepted(apnsID: id) }

        struct Failure: Decodable {
            let reason: String
            let timestamp: Double?
        }
        let failure = try? JSONDecoder().decode(Failure.self, from: reply.body)
        // Only a plain code word is passed on, because callers may log it.
        let reason = failure.map(\.reason).flatMap {
            $0.range(of: "\\A[A-Za-z]{1,64}\\z", options: .regularExpression) != nil ? $0 : nil
        } ?? "HTTP\(reply.status)"

        switch (reply.status, reason) {
        case (410, _), (400, "BadDeviceToken"):
            return .deviceTokenInvalid(reason, since: failure?.timestamp.map { Date(timeIntervalSince1970: $0 / 1000) })
        case (429, _):
            return .rateLimited(reason)
        case (400, "IdleTimeout"):
            return .unknown(reason)
        case (400..<500, _):
            return .misconfigured(reason)
        default:
            // Includes 5xx. Apple allows a retry after 15 minutes but does not promise the push was dropped.
            return .unknown(reason)
        }
    }

    private static func outcome(of error: Error) -> PushOutcome {
        guard let code = (error as? URLError)?.code else { return .unknown("TransportFailed") }
        let label = "URLError\(code.rawValue)"
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return .notSent(label)
        default:
            return .unknown(label)
        }
    }
}
