import CryptoKit
import Foundation
import Testing
@testable import AgentPulse

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let deviceHex = String(repeating: "ab", count: 32)

private func makeCredentials(key: P256.Signing.PrivateKey = .init(), environment: APNsEnvironment = .development) throws -> APNsCredentials {
    try APNsCredentials(privateKey: key.pemRepresentation, keyID: "ABC123DEFG", teamID: "DEF123GHIJ",
                        bundleID: "com.example.pulse", environment: environment)
}

private func decodeBase64URL(_ text: Substring) throws -> Data {
    var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while !base64.count.isMultiple(of: 4) { base64 += "=" }
    return try #require(Data(base64Encoded: base64))
}

private func json(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Stands in for Apple: records each request and answers from a script.
private final class FakeTransport: APNsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let reply: Result<APNsReply, any Error>

    init(status: Int = 200, body: String = "") { reply = .success(APNsReply(status: status, body: Data(body.utf8))) }
    init(error: any Error) { reply = .failure(error) }

    var requests: [URLRequest] { lock.withLock { recorded } }

    func send(_ request: URLRequest) async throws -> APNsReply {
        lock.withLock { recorded.append(request) }
        return try reply.get()
    }
}

private final class TestClock: @unchecked Sendable {
    var now = start
}

// MARK: - Provider token

@Suite struct APNsProviderTokenTests {
    @Test func isASignedES256TokenWithApplesFields() throws {
        let key = P256.Signing.PrivateKey()
        var token = APNsProviderToken(credentials: try makeCredentials(key: key))
        let text = try token.text(at: start)
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        try #require(parts.count == 3)
        #expect(!text.contains("=") && !text.contains("+") && !text.contains("/"))

        let header = try json(decodeBase64URL(parts[0]))
        #expect(header as? [String: String] == ["alg": "ES256", "kid": "ABC123DEFG"])
        let claims = try json(decodeBase64URL(parts[1]))
        #expect(Set(claims.keys) == ["iss", "iat"])
        #expect(claims["iss"] as? String == "DEF123GHIJ")
        #expect(claims["iat"] as? Int == 1_800_000_000)

        let raw = try decodeBase64URL(parts[2])
        #expect(raw.count == 64)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        let message = Data("\(parts[0]).\(parts[1])".utf8)
        #expect(key.publicKey.isValidSignature(signature, for: message))
        #expect(!P256.Signing.PrivateKey().publicKey.isValidSignature(signature, for: message))
    }

    @Test func isReusedThenRefreshedInsideApplesWindow() throws {
        // Apple: no more than once every 20 minutes, no less than once every 60.
        #expect(APNsProviderToken.lifetime >= 20 * 60 && APNsProviderToken.lifetime < 60 * 60)

        var token = APNsProviderToken(credentials: try makeCredentials())
        let first = try token.text(at: start)
        #expect(try token.text(at: start.addingTimeInterval(APNsProviderToken.lifetime - 1)) == first)
        let second = try token.text(at: start.addingTimeInterval(APNsProviderToken.lifetime))
        #expect(second != first)
    }

    @Test func isReplacedWhenTheClockIsSetBack() throws {
        var token = APNsProviderToken(credentials: try makeCredentials())
        let first = try token.text(at: start)
        #expect(try token.text(at: start.addingTimeInterval(-3600)) != first)
    }
}

// MARK: - Credentials

@Suite struct APNsCredentialTests {
    private func withStore(_ body: (APNsCredentialStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentpulse-apns-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(APNsCredentialStore(url: folder.appendingPathComponent("apns.json")))
    }

    private func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    @Test func savesToAnOwnerOnlyFileAndReadsBack() throws {
        try withStore { store in
            #expect(try store.read() == nil)
            let saved = try makeCredentials(environment: .production)
            try store.save(saved)

            #expect(try mode(store.url) == 0o600)
            let read = try #require(try store.read())
            #expect(read.signingKey.rawRepresentation == saved.signingKey.rawRepresentation)
            #expect([read.keyID, read.teamID, read.bundleID] == ["ABC123DEFG", "DEF123GHIJ", "com.example.pulse"])
            #expect(read.environment == .production)
            // No draft is left beside it.
            #expect(try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path) == ["apns.json"])

            try store.remove()
            #expect(try store.read() == nil)
        }
    }

    @Test func refusesAFileOthersCanReadAndTightensItOnSave() throws {
        try withStore { store in
            try store.save(makeCredentials())
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
            #expect(throws: APNsCredentialStore.Problem.openToOthers) { try store.read() }

            try store.save(makeCredentials())
            #expect(try mode(store.url) == 0o600)
            #expect(try store.read() != nil)
        }
    }

    @Test func reportsADamagedFile() throws {
        try withStore { store in
            try store.save(makeCredentials())
            // Writing in place keeps the owner-only permissions.
            try Data("{".utf8).write(to: store.url)
            #expect(throws: APNsCredentialStore.Problem.unreadable) { try store.read() }

            try Data(#"{"privateKey":"x","keyID":"ABC123DEFG","teamID":"DEF123GHIJ","bundleID":"a.b","environment":"production"}"#.utf8)
                .write(to: store.url)
            #expect(throws: APNsCredentials.Problem.privateKey) { try store.read() }
        }
    }

    @Test func rejectsMalformedSettingsAndTrimsPastedOnes() throws {
        let pem = P256.Signing.PrivateKey().pemRepresentation
        func make(_ key: String = pem, _ keyID: String = "ABC123DEFG", _ teamID: String = "DEF123GHIJ", _ bundle: String = "a.b") throws -> APNsCredentials {
            try APNsCredentials(privateKey: key, keyID: keyID, teamID: teamID, bundleID: bundle, environment: .development)
        }
        #expect(throws: APNsCredentials.Problem.privateKey) { try make("not a key") }
        #expect(throws: APNsCredentials.Problem.keyID) { try make(pem, "short") }
        #expect(throws: APNsCredentials.Problem.teamID) { try make(pem, "ABC123DEFG", "DEF123GHI/") }
        #expect(throws: APNsCredentials.Problem.bundleID) { try make(pem, "ABC123DEFG", "DEF123GHIJ", "a b") }
        #expect(try make("\n\(pem)\n", " ABC123DEFG\n").keyID == "ABC123DEFG")
    }

    @Test func fingerprintFollowsEverySetting() throws {
        let key = P256.Signing.PrivateKey()
        func fingerprint(_ key: P256.Signing.PrivateKey, _ keyID: String = "ABC123DEFG", _ teamID: String = "DEF123GHIJ",
                         _ bundle: String = "a.b", _ environment: APNsEnvironment = .development) throws -> String {
            try APNsCredentials(privateKey: key.pemRepresentation, keyID: keyID, teamID: teamID, bundleID: bundle,
                                environment: environment).fingerprint
        }
        let original = try fingerprint(key)
        #expect(try fingerprint(key) == original)
        let changed = try [
            fingerprint(.init()), fingerprint(key, "ABC123DEFH"), fingerprint(key, "ABC123DEFG", "DEF123GHIK"),
            fingerprint(key, "ABC123DEFG", "DEF123GHIJ", "a.c"), fingerprint(key, "ABC123DEFG", "DEF123GHIJ", "a.b", .production),
        ]
        #expect(Set(changed + [original]).count == 6)
    }

    @Test func secretsDoNotAppearWhenPrintedOrDumped() throws {
        let credentials = try makeCredentials()
        var provider = APNsProviderToken(credentials: credentials)
        let jwt = try provider.text(at: start)
        let device = try #require(APNsDeviceToken(hex: deviceHex))

        var shown = "\(credentials) \(provider) \(device) \(String(reflecting: credentials)) \([device])"
        dump(credentials, to: &shown)
        dump(provider, to: &shown)
        dump(device, to: &shown)
        for secret in [jwt, deviceHex, "ABC123DEFG", "PRIVATE KEY"] { #expect(!shown.contains(secret)) }
    }
}

// MARK: - Notice

@Suite struct PushNoticeTests {
    @Test func alertHoldsOnlyFixedTextAndARandomID() throws {
        let expected: [(PushNeed, PushLanguage, String)] = [
            (.decision, .chinese, "有 1 件事等你决定"),
            (.decision, .english, "1 thing needs your decision"),
            (.intervention, .chinese, "有 1 件事出了问题，需要你处理"),
            (.intervention, .english, "1 thing went wrong and needs you"),
        ]
        for (need, language, text) in expected {
            let id = PushNoticeID()
            let body = try json(PushNotice(id: id, kind: .alert(need, language)).payload)
            // The whole payload is compared, so any new field has to be added here on purpose.
            #expect(body as NSDictionary == ["aps": ["alert": ["body": text], "sound": "default"], "notice": id.text] as NSDictionary)
            #expect(UUID(uuidString: id.text) != nil)
        }
        #expect(PushNoticeID() != PushNoticeID())
    }

    @Test func withdrawalIsSilent() throws {
        let id = PushNoticeID()
        let body = try json(PushNotice(id: id, kind: .withdrawal).payload)
        #expect(body as NSDictionary == ["aps": ["content-available": 1], "withdraw": id.text] as NSDictionary)
    }
}

// MARK: - Sender

@Suite struct APNsSenderTests {
    private let device = APNsDeviceToken(hex: deviceHex.uppercased())!

    private func outcome(_ transport: FakeTransport) async throws -> PushOutcome {
        let sender = APNsSender(credentials: try makeCredentials(), transport: transport, now: { start })
        return await sender.send(PushNotice(id: PushNoticeID(), kind: .alert(.decision, .chinese)), to: device)
    }

    @Test(arguments: [(APNsEnvironment.development, "api.sandbox.push.apple.com"), (.production, "api.push.apple.com")])
    func postsAnAlertToTheEnvironmentsHost(environment: APNsEnvironment, host: String) async throws {
        let transport = FakeTransport()
        let credentials = try makeCredentials(environment: environment)
        let sender = APNsSender(credentials: credentials, transport: transport, now: { start })
        let notice = PushNotice(id: PushNoticeID(), kind: .alert(.decision, .chinese))
        let result = await sender.send(notice, to: device)

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://\(host)/3/device/\(deviceHex)")
        #expect(request.httpMethod == "POST")
        #expect(request.httpBody == notice.payload)
        #expect(request.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ey") == true)
        #expect(request.value(forHTTPHeaderField: "apns-topic") == "com.example.pulse")
        #expect(request.value(forHTTPHeaderField: "apns-push-type") == "alert")
        #expect(request.value(forHTTPHeaderField: "apns-priority") == "10")
        #expect(request.value(forHTTPHeaderField: "apns-expiration") == String(1_800_000_000 + Int(APNsSender.expiry)))
        #expect(request.value(forHTTPHeaderField: "apns-collapse-id") == notice.id.text)
        #expect(notice.id.text.utf8.count <= 64)

        let id = try #require(request.value(forHTTPHeaderField: "apns-id"))
        #expect(id == id.lowercased())
        #expect(result == .accepted(apnsID: try #require(UUID(uuidString: id))))
    }

    @Test func withdrawalIsALowPriorityBackgroundPushWithTheSameCollapseID() async throws {
        let transport = FakeTransport()
        let sender = APNsSender(credentials: try makeCredentials(), transport: transport, now: { start })
        let id = PushNoticeID()
        _ = await sender.send(PushNotice(id: id, kind: .alert(.decision, .english)), to: device)
        _ = await sender.send(PushNotice(id: id, kind: .withdrawal), to: device)

        try #require(transport.requests.count == 2)
        let withdrawal = transport.requests[1]
        #expect(withdrawal.value(forHTTPHeaderField: "apns-push-type") == "background")
        #expect(withdrawal.value(forHTTPHeaderField: "apns-priority") == "5")
        #expect(withdrawal.value(forHTTPHeaderField: "apns-topic") == "com.example.pulse")
        let collapse = transport.requests.map { $0.value(forHTTPHeaderField: "apns-collapse-id") }
        #expect(collapse[0] == collapse[1])
        let ids = transport.requests.map { $0.value(forHTTPHeaderField: "apns-id") }
        #expect(ids[0] != ids[1])
    }

    @Test func reusesTheProviderTokenAcrossPushesUntilItIsDue() async throws {
        let clock = TestClock()
        let transport = FakeTransport()
        let sender = APNsSender(credentials: try makeCredentials(), transport: transport, now: { clock.now })
        for delay in [0, 60, APNsProviderToken.lifetime] {
            clock.now = start.addingTimeInterval(delay)
            _ = await sender.send(PushNotice(id: PushNoticeID(), kind: .alert(.decision, .chinese)), to: device)
        }
        let tokens = transport.requests.map { $0.value(forHTTPHeaderField: "authorization") }
        #expect(tokens[0] == tokens[1])
        #expect(tokens[1] != tokens[2])
    }

    @Test(arguments: [
        (400, "BadDeviceToken", PushOutcome.deviceTokenInvalid("BadDeviceToken", since: nil)),
        (410, "ExpiredToken", .deviceTokenInvalid("ExpiredToken", since: nil)),
        (400, "DeviceTokenNotForTopic", .misconfigured("DeviceTokenNotForTopic")),
        (400, "BadTopic", .misconfigured("BadTopic")),
        (403, "InvalidProviderToken", .misconfigured("InvalidProviderToken")),
        (403, "ExpiredProviderToken", .misconfigured("ExpiredProviderToken")),
        (403, "BadEnvironmentKeyIdInToken", .misconfigured("BadEnvironmentKeyIdInToken")),
        (413, "PayloadTooLarge", .misconfigured("PayloadTooLarge")),
        (429, "TooManyRequests", .rateLimited("TooManyRequests")),
        (429, "TooManyProviderTokenUpdates", .rateLimited("TooManyProviderTokenUpdates")),
        (400, "IdleTimeout", .unknown("IdleTimeout")),
        (500, "InternalServerError", .unknown("InternalServerError")),
        (503, "Shutdown", .unknown("Shutdown")),
    ])
    func sortsApplesErrors(status: Int, reason: String, expected: PushOutcome) async throws {
        let transport = FakeTransport(status: status, body: #"{"reason":"\#(reason)"}"#)
        #expect(try await outcome(transport) == expected)
        #expect(transport.requests.count == 1)
    }

    @Test func keepsTheTimeAnUnregisteredTokenStoppedWorking() async throws {
        let transport = FakeTransport(status: 410, body: #"{"reason":"Unregistered","timestamp":1800000000000}"#)
        #expect(try await outcome(transport) == .deviceTokenInvalid("Unregistered", since: start))
    }

    @Test func passesOnOnlyAPlainReason() async throws {
        #expect(try await outcome(FakeTransport(status: 403, body: "<html>")) == .misconfigured("HTTP403"))
        #expect(try await outcome(FakeTransport(status: 400, body: #"{"reason":"token \#(deviceHex)"}"#)) == .misconfigured("HTTP400"))
        #expect(try await outcome(FakeTransport(status: 204)) == .unknown("HTTP204"))
    }

    @Test func separatesNeverSentFromUnknownAndDoesNotRetry() async throws {
        for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost] {
            #expect(try await outcome(FakeTransport(error: URLError(code))) == .notSent("URLError\(code.rawValue)"))
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled] {
            // A real URLError names the URL, which holds the device token.
            let url = URL(string: "https://api.push.apple.com/3/device/\(deviceHex)")!
            let transport = FakeTransport(error: URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: url]))
            let result = try await outcome(transport)
            #expect(result == .unknown("URLError\(code.rawValue)"))
            #expect(!"\(result)".contains(deviceHex))
            #expect(transport.requests.count == 1)
        }
        #expect(try await outcome(FakeTransport(error: CancellationError())) == .unknown("TransportFailed"))
    }

    @Test func deviceTokenMustBeHex() {
        #expect(APNsDeviceToken(hex: "AB01")?.hex == "ab01")
        for bad in ["", "abc", "zz", "ab/../cd", "abc\n"] { #expect(APNsDeviceToken(hex: bad) == nil) }
    }
}
