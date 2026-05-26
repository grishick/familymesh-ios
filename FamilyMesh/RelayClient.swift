import Foundation

private func relayLog(_ msg: String) {
    NSLog("[RelayClient] %@", msg)
}

enum RelayClientError: LocalizedError {
    case invalidURL
    /// HTTP 401 — bearer token revoked (e.g. admin removed this device from the relay).
    case sessionRevoked
    case httpStatus(Int, String?)
    /// `POST /auth/resume` returned 400 — this mesh node has no device row yet; try another roster URL.
    case resumeDeviceMissingOnThisRelay(String?)
    case badResponse

    /// Whether to try the next relay URL (desktop relay-settings + network errors).
    var shouldTryNextRelay: Bool {
        switch self {
        case .sessionRevoked:
            return false
        case .invalidURL, .badResponse:
            return false
        case .resumeDeviceMissingOnThisRelay:
            return true
        case let .httpStatus(code, _):
            if code == 401 { return false }
            if code >= 400, code < 500 {
                /* Transient client or routing errors — try another roster URL when mesh/failover is configured. */
                if code == 404 || code == 408 || code == 425 || code == 429 { return true }
                /*
                 Redeeming an invite may legitimately fail on one mesh node even though it exists on another
                 (either because the QR listed multiple relays, or because mesh replication is temporarily behind).
                 Keep trying the other relay URLs in that case.
                 */
                if code == 400, let body = errorDescription?.lowercased() {
                    if body.contains("does not have this invite code") { return true }
                }
                return false
            }
            return code >= 500
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid relay URL."
        case .sessionRevoked:
            return "Relay session ended. Sign in again with a new invite."
        case let .httpStatus(code, body):
            if let body, !body.isEmpty { return body }
            return "HTTP \(code)"
        case let .resumeDeviceMissingOnThisRelay(body):
            if let body, !body.isEmpty { return body }
            return "This relay does not have this device on file."
        case .badResponse:
            return "Unexpected response from relay."
        }
    }
}

struct RelayPeerRow: Sendable {
    var fingerprint: String
    var publicKey: String
    var displayName: String?
    var avatarDataUrl: String?
}

struct RelayRosterEntry: Sendable {
    var id: String
    var url: String
}

/// `GET /sync` — envelopes plus optional mesh roster from the answering relay.
struct RelaySyncBatch: Sendable {
    var envelopes: [SessionEnvelope]
    var relays: [RelayRosterEntry]
}

/// `GET /history` — ciphertext archive pages (relay row-id cursor).
struct RelayHistoryPage: Sendable {
    var envelopes: [SessionEnvelope]
    var relays: [RelayRosterEntry]
    var nextAfterRowId: Int64
    var hasMore: Bool
    var historyDays: Int
}

struct RelayAttachmentCapabilities: Sendable {
    var maxAttachmentDecodedBytes: Int
    var maxPlaintextPayloadBytes: Int?
    var remoteAttachmentsSupported: Bool
    /// `PUT /attachments/:id` body limit when blobs are hosted on relay object storage.
    var maxRelayAttachmentBodyBytes: Int
    /// When set, relay mints LiveKit tokens (`POST /call/livekit-token`).
    var livekitUrl: String?
    /// Relay minimum client threat mode for new sign-ins.
    var minThreatMode: String?
}

struct LiveKitTokenBundle: @unchecked Sendable {
    var url: String
    var token: String
    /// Optional TURN/STUN list from relay (`LIVEKIT_TURN_JSON`), JSON-encoded array.
    var iceServersJSON: Data?
}

struct ReachabilityTelemetryResult: Sendable {
    var relayId: String
    var relayUrl: String
    var livekitUrl: String?
    var relayReachable: Bool
    var livekitReachable: Bool?
    var latencyBucketMs: String?
    var failure: String?
}

/// Successful `/auth/redeem` or `/auth/resume` — mesh relays echo the roster in the same JSON as `GET /relays`.
struct RelayAuthSession: Sendable {
    var token: String
    var relaysFromAuth: [RelayRosterEntry]
    /// Public profile from relay (same fingerprint), for new-device restore.
    var relayProfileDisplayName: String?
    var relayProfileAvatarDataUrl: String?
    /// Mirrored device PIN hash from relay, when present.
    var localAccountUsername: String?
    var localAccountSaltHex: String?
    var localAccountHashHex: String?
    /// Admin forced PIN rotation — client must run onboarding / new PIN.
    var passwordChangeRequired: Bool
    /// Relay's effective minimum Threat Mode. Drives auto-bump after redeem/resume per
    /// `docs/PLAN_THREAT_MODE_ENCRYPTED_STORAGE.md` (client-mode-on-signup).
    var minThreatMode: String?
}

struct RelayClient: Sendable {
    /// Default relay ciphertext upload limit when `GET /capabilities` omits `maxRelayAttachmentBodyBytes`.
    private static let defaultMaxRelayBody = 256 * 1024 * 1024

    private let session: URLSession
    private let publicTimeoutSeconds: TimeInterval

    init(session: URLSession = .shared, publicTimeoutSeconds: TimeInterval = 10) {
        self.session = session
        self.publicTimeoutSeconds = min(60, max(1, publicTimeoutSeconds))
    }

    private static func normalizeBaseURL(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func health(baseURL: String) async throws -> String {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/health") else { throw RelayClientError.invalidURL }
        return try await getString(u, token: nil, timeoutSeconds: publicTimeoutSeconds)
    }

    func version(baseURL: String) async throws -> String {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/version") else { throw RelayClientError.invalidURL }
        return try await getString(u, token: nil, timeoutSeconds: publicTimeoutSeconds)
    }

    func capabilities(baseURL: String, bearerToken: String?) async throws -> RelayAttachmentCapabilities {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/capabilities") else { throw RelayClientError.invalidURL }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = publicTimeoutSeconds
        if let bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        let sentBearer = (bearerToken?.isEmpty == false)
        if http.statusCode == 401 {
            if sentBearer { throw RelayClientError.sessionRevoked }
            throw RelayClientError.httpStatus(401, String(data: data, encoding: .utf8))
        }
        guard http.statusCode >= 200 && http.statusCode < 300 else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RelayClientError.badResponse
        }
        let attParsed: Int? = Self.parseCapabilitiesInt(obj["maxAttachmentDecodedBytes"])
        guard let attParsed, attParsed >= 524_288 else { throw RelayClientError.badResponse }
        let ptRaw = Self.parseCapabilitiesInt(obj["maxPlaintextPayloadBytes"])
        let pt = ptRaw.flatMap { $0 > 0 ? $0 : nil }
        let remote: Bool =
            switch obj["remoteAttachmentsSupported"] {
            case let b as Bool: b
            case let n as NSNumber: n.boolValue
            case let s as String: s == "1" || s.lowercased() == "true"
            default: false
            }
        let mrbParsed =
            Self.parseCapabilitiesInt(obj["maxRelayAttachmentBodyBytes"])
                .flatMap { $0 >= 1024 ? $0 : nil } ?? RelayClient.defaultMaxRelayBody
        let lkRaw = obj["livekitUrl"]
        let livekitUrl: String? = {
            guard let s = lkRaw as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }()
        let mtRaw = obj["minThreatMode"]
        let minThreatMode: String? = {
            guard let s = mtRaw as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t == "housecat" || t == "indoorOutdoor" || t == "feral" { return t }
            return nil
        }()
        return RelayAttachmentCapabilities(
            maxAttachmentDecodedBytes: attParsed,
            maxPlaintextPayloadBytes: pt,
            remoteAttachmentsSupported: remote,
            maxRelayAttachmentBodyBytes: mrbParsed,
            livekitUrl: livekitUrl,
            minThreatMode: minThreatMode
        )
    }

    func liveKitToken(baseURL: String, token: String, room: String, displayName: String?) async throws -> LiveKitTokenBundle {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/call/livekit-token") else { throw RelayClientError.invalidURL }
        var payload: [String: Any] = ["room": room]
        if let dn = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !dn.isEmpty {
            payload["name"] = String(dn.prefix(80))
        }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        req.timeoutInterval = 30
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
        guard let jo = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = jo["url"] as? String,
              let jwt = jo["token"] as? String,
              !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !jwt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw RelayClientError.badResponse
        }
        let iceJSON: Data? =
            if let arr = jo["iceServers"] {
                try? JSONSerialization.data(withJSONObject: arr)
            } else {
                nil
            }
        return LiveKitTokenBundle(
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            token: jwt.trimmingCharacters(in: .whitespacesAndNewlines),
            iceServersJSON: iceJSON
        )
    }

    func probeLiveKitWebSocket(
        livekitUrl: String,
        participantToken: String,
        timeoutSeconds: TimeInterval = 5
    ) async -> Bool {
        guard let request = Self.liveKitProbeRequest(livekitUrl: livekitUrl, participantToken: participantToken) else {
            return false
        }

        final class ProbeState: @unchecked Sendable {
            private let lock = NSLock()
            private var settled = false
            private let task: URLSessionWebSocketTask
            private let continuation: CheckedContinuation<Bool, Never>

            init(task: URLSessionWebSocketTask, continuation: CheckedContinuation<Bool, Never>) {
                self.task = task
                self.continuation = continuation
            }

            func finish(_ ok: Bool) {
                lock.lock()
                if settled {
                    lock.unlock()
                    return
                }
                settled = true
                lock.unlock()
                task.cancel(with: .goingAway, reason: nil)
                continuation.resume(returning: ok)
            }
        }

        return await withCheckedContinuation { continuation in
            let task = session.webSocketTask(with: request)
            let state = ProbeState(task: task, continuation: continuation)
            task.resume()
            task.sendPing { error in
                state.finish(error == nil)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + min(10, max(1, timeoutSeconds))) {
                state.finish(false)
            }
        }
    }

    static func liveKitProbeURL(livekitUrl: String, participantToken: String) -> URL? {
        LiveKitReachability.probeURL(livekitUrl: livekitUrl, participantToken: participantToken)
    }

    static func liveKitProbeRequest(livekitUrl: String, participantToken: String) -> URLRequest? {
        LiveKitReachability.probeRequest(livekitUrl: livekitUrl, participantToken: participantToken)
    }

    func postReachabilityTelemetry(
        baseURL: String,
        token: String,
        clientPlatform: String,
        appVersion: String?,
        threatMode: String?,
        results: [ReachabilityTelemetryResult]
    ) async throws {
        guard !results.isEmpty else { return }
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/telemetry/reachability") else { throw RelayClientError.invalidURL }
        let rows = results.prefix(50).map { r -> [String: Any] in
            var row: [String: Any] = [
                "relayId": r.relayId,
                "relayUrl": r.relayUrl,
                "relayReachable": r.relayReachable,
            ]
            if let livekitUrl = r.livekitUrl, !livekitUrl.isEmpty { row["livekitUrl"] = livekitUrl }
            if let livekitReachable = r.livekitReachable { row["livekitReachable"] = livekitReachable }
            if let latencyBucketMs = r.latencyBucketMs, !latencyBucketMs.isEmpty { row["latencyBucketMs"] = latencyBucketMs }
            if let failure = r.failure, !failure.isEmpty { row["failure"] = failure }
            return row
        }
        var payload: [String: Any] = [
            "observedAt": Int64(Date().timeIntervalSince1970 * 1000),
            "clientPlatform": clientPlatform,
            "results": Array(rows),
        ]
        if let appVersion, !appVersion.isEmpty { payload["appVersion"] = appVersion }
        if let threatMode, !threatMode.isEmpty { payload["threatMode"] = threatMode }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        req.timeoutInterval = 15
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
    }

    func reserveAttachment(baseURL: String, token: String, recipientsFingerprints: [String]) async throws -> String {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/attachments") else { throw RelayClientError.invalidURL }
        let body = ["recipients": recipientsFingerprints] as [String: Any]
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, Self.errorBody(from: data))
        }
        guard let jo = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let aid = jo["attachmentId"] as? String,
              !aid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw RelayClientError.badResponse
        }
        return aid.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func uploadAttachment(baseURL: String, token: String, attachmentId: String, ciphertext: Data) async throws {
        let root = Self.normalizeBaseURL(baseURL)
        let enc = attachmentId.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed) ?? attachmentId
        guard let u = URL(string: "\(root)/attachments/\(enc)") else { throw RelayClientError.invalidURL }
        var req = URLRequest(url: u)
        req.httpMethod = "PUT"
        req.timeoutInterval = 600
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = ciphertext
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard http.statusCode == 204 else {
            throw RelayClientError.httpStatus(http.statusCode, Self.errorBody(from: data))
        }
    }

    func downloadAttachment(baseURL: String, token: String, attachmentId: String) async throws -> Data {
        let root = Self.normalizeBaseURL(baseURL)
        let enc = attachmentId.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed) ?? attachmentId
        guard let u = URL(string: "\(root)/attachments/\(enc)") else { throw RelayClientError.invalidURL }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 600
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode), !data.isEmpty else {
            throw RelayClientError.httpStatus(http.statusCode, Self.errorBody(from: data))
        }
        return data
    }

    private static func errorBody(from data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let e = obj["error"] as? String { return e }
        return String(data: data, encoding: .utf8)
    }

    private static func parseCapabilitiesInt(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double, d.isFinite { return Int(d) }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    private static func threatModeMinimumFrom403Body(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? String,
              err == "threat_mode_too_low",
              let min = obj["minimum"] as? String
        else { return nil }
        let t = min.trimmingCharacters(in: .whitespacesAndNewlines)
        if t == "housecat" || t == "indoorOutdoor" || t == "feral" { return t }
        return nil
    }

    private func postRedeemJSONObject(_ url: URL, body: [String: Any]) async throws -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        return (http.statusCode, data)
    }

    func redeemInvite(baseURL: String, code: String, fingerprintHex: String, publicKeyBase64: String) async throws -> RelayAuthSession {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/auth/redeem") else { throw RelayClientError.invalidURL }
        var mode = "housecat"
        for _ in 0 ..< 4 {
            let (status, data) = try await postRedeemJSONObject(u, body: [
                "code": code,
                "fingerprint": fingerprintHex,
                "publicKey": publicKeyBase64,
                "clientThreatMode": mode,
            ])
            if (200 ... 299).contains(status) {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = obj["token"] as? String
                else { throw RelayClientError.badResponse }
                return Self.parseAuthSession(obj: obj, token: token)
            }
            if status == 403, let next = Self.threatModeMinimumFrom403Body(data) {
                mode = next
                continue
            }
            let errMsg: String? = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = obj["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            throw RelayClientError.httpStatus(status, errMsg)
        }
        throw RelayClientError.httpStatus(403, "threat_mode_too_low")
    }

    func redeemInviteSecret(
        baseURL: String,
        inviteSecretBase64: String,
        fingerprintHex: String,
        publicKeyBase64: String
    ) async throws -> RelayAuthSession {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/auth/redeem-secret") else { throw RelayClientError.invalidURL }
        var mode = "housecat"
        for _ in 0 ..< 4 {
            let (status, data) = try await postRedeemJSONObject(u, body: [
                "inviteSecret": inviteSecretBase64,
                "fingerprint": fingerprintHex,
                "publicKey": publicKeyBase64,
                "clientThreatMode": mode,
            ])
            if (200 ... 299).contains(status) {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = obj["token"] as? String
                else { throw RelayClientError.badResponse }
                return Self.parseAuthSession(obj: obj, token: token)
            }
            if status == 403, let next = Self.threatModeMinimumFrom403Body(data) {
                mode = next
                continue
            }
            let errMsg: String? = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = obj["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            throw RelayClientError.httpStatus(status, errMsg)
        }
        throw RelayClientError.httpStatus(403, "threat_mode_too_low")
    }

    func resumeSession(baseURL: String, fingerprintHex: String, publicKeyBase64: String) async throws -> RelayAuthSession {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/auth/resume") else { throw RelayClientError.invalidURL }
        let body: [String: String] = [
            "fingerprint": fingerprintHex,
            "publicKey": publicKeyBase64,
        ]
        return try await postJSON(u, body: body, token: nil, resume400TryNextRelay: true) { data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = obj["token"] as? String
            else { throw RelayClientError.badResponse }
            return Self.parseAuthSession(obj: obj, token: token)
        }
    }

    private static func parseAuthSession(obj: [String: Any], token: String) -> RelayAuthSession {
        var rpd: String?
        var rpa: String?
        if let rp = obj["relayProfile"] as? [String: Any] {
            if let s = rp["displayName"] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { rpd = s }
            if let s = rp["avatarDataUrl"] as? String, !s.isEmpty { rpa = s }
        }
        var lua: String?
        var lus: String?
        var luh: String?
        if let la = obj["localAccount"] as? [String: Any],
           let u = la["username"] as? String,
           let s = la["saltHex"] as? String,
           let h = la["hashHex"] as? String,
           !u.isEmpty, !s.isEmpty, !h.isEmpty
        {
            lua = u
            lus = s
            luh = h
        }
        let pcr = (obj["passwordChangeRequired"] as? Bool) == true
        let mtRaw = obj["minThreatMode"]
        let mt: String? = {
            guard let s = mtRaw as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t == "housecat" || t == "indoorOutdoor" || t == "feral") ? t : nil
        }()
        return RelayAuthSession(
            token: token,
            relaysFromAuth: parseRelaysArray(obj["relays"]),
            relayProfileDisplayName: rpd,
            relayProfileAvatarDataUrl: rpa,
            localAccountUsername: lua,
            localAccountSaltHex: lus,
            localAccountHashHex: luh,
            passwordChangeRequired: pcr,
            minThreatMode: mt
        )
    }

    private static func parseRelaysArray(_ any: Any?) -> [RelayRosterEntry] {
        guard let arr = any as? [[String: Any]] else { return [] }
        return arr.compactMap { p in
            guard let id = p["id"] as? String, let url = p["url"] as? String else { return nil }
            return RelayRosterEntry(id: id, url: url)
        }
    }

    /// `GET /relays` — 401 is plain HTTP (wrong relay / invalid token on that host), not `sessionRevoked`, so callers can try fallbacks without signing the user out.
    func fetchRelaysDirectory(baseURL: String, token: String) async throws -> (relayId: String?, relays: [RelayRosterEntry]) {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/relays") else { throw RelayClientError.invalidURL }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RelayClientError.badResponse }
        let rid = obj["relayId"] as? String
        let arr = obj["relays"] as? [[String: Any]] ?? []
        let relays: [RelayRosterEntry] = arr.compactMap { p in
            guard let id = p["id"] as? String, let url = p["url"] as? String else { return nil }
            return RelayRosterEntry(id: id, url: url)
        }
        return (rid, relays)
    }

    func listPeers(baseURL: String, token: String) async throws -> [RelayPeerRow] {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/peers") else { throw RelayClientError.invalidURL }
        let data = try await getData(u, token: token)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["peers"] as? [[String: Any]]
        else { throw RelayClientError.badResponse }
        return arr.compactMap { p in
            guard let fp = p["fingerprint"] as? String, let pk = p["publicKey"] as? String else { return nil }
            let dn = p["displayName"] as? String
            let av: String? =
                if p["avatarDataUrl"] is NSNull { nil }
                else { p["avatarDataUrl"] as? String }
            return RelayPeerRow(fingerprint: fp, publicKey: pk, displayName: dn, avatarDataUrl: av)
        }
    }

    func brandLogo(baseURL: String, token: String) async throws -> Data {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/brand/logo.png") else { throw RelayClientError.invalidURL }
        return try await getData(u, token: token)
    }

    func sync(baseURL: String, token: String, recipientFingerprint: String) async throws -> RelaySyncBatch {
        let root = Self.normalizeBaseURL(baseURL)
        var comp = URLComponents(string: "\(root)/sync")
        comp?.queryItems = [URLQueryItem(name: "recipient", value: recipientFingerprint)]
        guard let u = comp?.url else { throw RelayClientError.invalidURL }
        relayLog("GET /sync base=\(root) recipient=\(recipientFingerprint.prefix(12))…")
        let data = try await getData(u, token: token)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envs = obj["envelopes"] as? [[String: Any]]
        else { throw RelayClientError.badResponse }
        let envelopes = try envs.map { try Self.parseEnvelope($0) }
        let relays = Self.parseRelaysArray(obj["relays"])
        relayLog("GET /sync ok envelopes=\(envelopes.count) relays=\(relays.count)")
        return RelaySyncBatch(envelopes: envelopes, relays: relays)
    }

    func historyPage(
        baseURL: String,
        token: String,
        recipientFingerprint: String,
        afterRowId: Int64,
        limit: Int
    ) async throws -> RelayHistoryPage {
        let root = Self.normalizeBaseURL(baseURL)
        var comp = URLComponents(string: "\(root)/history")
        comp?.queryItems = [
            URLQueryItem(name: "recipient", value: recipientFingerprint),
            URLQueryItem(name: "after", value: String(afterRowId)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let u = comp?.url else { throw RelayClientError.invalidURL }
        relayLog("GET /history base=\(root) recipient=\(recipientFingerprint.prefix(12))… after=\(afterRowId) limit=\(limit)")
        let data = try await getData(u, token: token)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envs = obj["envelopes"] as? [[String: Any]]
        else { throw RelayClientError.badResponse }
        let envelopes = try envs.map { try Self.parseEnvelope($0) }
        let relays = Self.parseRelaysArray(obj["relays"])
        let nextAny = obj["nextAfter"]
        let nextAfterRowId: Int64 =
            if let x = nextAny as? Int64 { x }
            else if let i = nextAny as? Int { Int64(i) }
            else if let d = nextAny as? Double { Int64(d) }
            else if let n = nextAny as? NSNumber { n.int64Value }
            else { 0 }
        let hasMore = (obj["hasMore"] as? Bool) == true
        let historyDays =
            if let i = obj["historyDays"] as? Int { i }
            else if let d = obj["historyDays"] as? Double { Int(d) }
            else if let n = obj["historyDays"] as? NSNumber { n.intValue }
            else { 0 }
        relayLog("GET /history ok envelopes=\(envelopes.count) historyDays=\(historyDays) nextAfter=\(nextAfterRowId) hasMore=\(hasMore) relays=\(relays.count)")
        return RelayHistoryPage(
            envelopes: envelopes,
            relays: relays,
            nextAfterRowId: nextAfterRowId,
            hasMore: hasMore,
            historyDays: historyDays
        )
    }

    /// Returns roster entries from the `202` body when the relay includes them (mesh directory).
    @discardableResult
    func ingest(baseURL: String, token: String, envelope: SessionEnvelope) async throws -> [RelayRosterEntry] {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/ingest") else { throw RelayClientError.invalidURL }
        let envObj = Self.envelopeToJson(envelope)
        let body: [String: Any] = ["envelope": envObj]
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            let errMsg: String? = {
                if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = o["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            throw RelayClientError.httpStatus(http.statusCode, errMsg)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return Self.parseRelaysArray(obj["relays"])
    }

    /// Read-receipt DM envelopes: relay queues like `/ingest` but uses silent (background) APN wakes only.
    @discardableResult
    func ingestReadReceipt(baseURL: String, token: String, envelope: SessionEnvelope) async throws -> [RelayRosterEntry] {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/ingest-read-receipt") else { throw RelayClientError.invalidURL }
        let envObj = Self.envelopeToJson(envelope)
        let body: [String: Any] = ["envelope": envObj]
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            let errMsg: String? = {
                if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = o["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            throw RelayClientError.httpStatus(http.statusCode, errMsg)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return Self.parseRelaysArray(obj["relays"])
    }

    func registerApnsDeviceToken(baseURL: String, token: String, deviceTokenHex: String) async throws {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/device/apns-token") else { throw RelayClientError.invalidURL }
        let body: [String: String] = ["deviceTokenHex": deviceTokenHex.lowercased()]
        _ = try await postJSON(u, body: body, token: token, resume400TryNextRelay: false) { _ in true }
    }

    func unregisterApnsDeviceToken(baseURL: String, token: String, deviceTokenHex: String) async throws {
        let root = Self.normalizeBaseURL(baseURL)
        var comp = URLComponents(string: "\(root)/device/apns-token")
        comp?.queryItems = [URLQueryItem(name: "token", value: deviceTokenHex.lowercased())]
        guard let u = comp?.url else { throw RelayClientError.invalidURL }
        var req = URLRequest(url: u)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
    }

    func postProfile(baseURL: String, token: String, displayName: String, avatarDataUrl: String?) async throws {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/profile") else { throw RelayClientError.invalidURL }
        var body: [String: Any] = ["displayName": displayName]
        if let av = avatarDataUrl {
            body["avatarDataUrl"] = av
        } else {
            body["avatarDataUrl"] = NSNull()
        }
        try await postJSONDict(u, body: body, token: token)
    }

    func postLocalAccountCredentials(baseURL: String, token: String, username: String, saltHex: String, hashHex: String) async throws {
        let root = Self.normalizeBaseURL(baseURL)
        guard let u = URL(string: "\(root)/account/local-credentials") else { throw RelayClientError.invalidURL }
        let body: [String: Any] = ["username": username, "saltHex": saltHex, "hashHex": hashHex]
        try await postJSONDict(u, body: body, token: token)
    }

    // MARK: - Wire JSON

    private static func parseEnvelope(_ p: [String: Any]) throws -> SessionEnvelope {
        guard let id = p["id"] as? String,
              let sf = p["senderFingerprint"] as? String,
              let rf = p["recipientFingerprint"] as? String,
              let ctB64 = p["ciphertext"] as? String,
              let nonceB64 = p["nonce"] as? String,
              let counterVal = p["counter"]
        else { throw RelayClientError.badResponse }
        let counter: Int =
            if let i = counterVal as? Int { i }
            else if let d = counterVal as? Double { Int(d) }
            else if let n = counterVal as? NSNumber { n.intValue }
            else { throw RelayClientError.badResponse }
        let createdAt: Int64 =
            if let x = p["createdAt"] as? Int64 { x }
            else if let i = p["createdAt"] as? Int { Int64(i) }
            else if let d = p["createdAt"] as? Double { Int64(d) }
            else if let n = p["createdAt"] as? NSNumber { n.int64Value }
            else { throw RelayClientError.badResponse }
        guard let ct = Data(base64Encoded: Self.normalizeB64(ctB64)),
              let nonce = Data(base64Encoded: Self.normalizeB64(nonceB64))
        else { throw RelayClientError.badResponse }
        let mem: [String]? =
            if let a = p["channelMemberFingerprints"] as? [String] { a }
            else { nil }
        let cid = p["channelId"] as? String
        let cname = p["channelName"] as? String
        let cow = p["channelOwnerFingerprint"] as? String
        let cat = p["relayPushCategory"] as? String
        return SessionEnvelope(
            id: id,
            senderFingerprint: sf,
            recipientFingerprint: rf,
            ciphertext: ct,
            nonce: nonce,
            counter: counter,
            createdAt: createdAt,
            channelId: cid.flatMap { $0.isEmpty ? nil : $0 },
            channelName: cname.flatMap { $0.isEmpty ? nil : $0 },
            channelMemberFingerprints: mem,
            channelOwnerFingerprint: cow.flatMap { $0.isEmpty ? nil : $0 },
            relayPushCategory: cat.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    private static func normalizeB64(_ s: String) -> String {
        var x = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if x.contains("-") || x.contains("_") {
            x = x.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        }
        while x.count % 4 != 0 { x += "=" }
        return x
    }

    static func envelopeToJson(_ env: SessionEnvelope) -> [String: Any] {
        var o: [String: Any] = [
            "id": env.id,
            "senderFingerprint": env.senderFingerprint,
            "recipientFingerprint": env.recipientFingerprint,
            "ciphertext": env.ciphertext.base64EncodedString(),
            "nonce": env.nonce.base64EncodedString(),
            "counter": env.counter,
            "createdAt": env.createdAt,
        ]
        if let c = env.channelId { o["channelId"] = c }
        if let n = env.channelName { o["channelName"] = n }
        if let m = env.channelMemberFingerprints, !m.isEmpty { o["channelMemberFingerprints"] = m }
        if let ow = env.channelOwnerFingerprint { o["channelOwnerFingerprint"] = ow }
        if let cat = env.relayPushCategory { o["relayPushCategory"] = cat }
        return o
    }

    private func getString(_ url: URL, token: String?, timeoutSeconds: TimeInterval? = nil) async throws -> String {
        let data = try await getData(url, token: token, timeoutSeconds: timeoutSeconds)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func getData(_ url: URL, token: String?, timeoutSeconds: TimeInterval? = nil) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeoutSeconds ?? 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if token != nil, http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
        }
        return data
    }

    private func postJSON<T: Sendable>(
        _ url: URL,
        body: [String: String],
        token: String?,
        resume400TryNextRelay: Bool,
        parse: @Sendable (Data) throws -> T
    ) async throws -> T {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if token != nil, http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            let errMsg: String? = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = obj["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            if resume400TryNextRelay, http.statusCode == 400 {
                throw RelayClientError.resumeDeviceMissingOnThisRelay(errMsg)
            }
            throw RelayClientError.httpStatus(http.statusCode, errMsg)
        }
        return try parse(data)
    }

    private func postJSONDict(_ url: URL, body: [String: Any], token: String) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, res) = try await session.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw RelayClientError.badResponse }
        if http.statusCode == 401 { throw RelayClientError.sessionRevoked }
        guard (200 ... 299).contains(http.statusCode) else {
            let errMsg: String? = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let e = obj["error"] as? String { return e }
                return String(data: data, encoding: .utf8)
            }()
            throw RelayClientError.httpStatus(http.statusCode, errMsg)
        }
    }
}
