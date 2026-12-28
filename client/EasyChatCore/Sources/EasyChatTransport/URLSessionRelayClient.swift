import EasyChatCrypto
import EasyChatDomain
import Foundation

public enum RelayClientError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case httpStatus(Int, String)
    case missingAuthToken
    case decodingFailed
    case mediaPartUploadFailed(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "中转服务地址无效"
        case .httpStatus(let code, let msg):
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "中转服务返回 HTTP \(code)" : "HTTP \(code)：\(trimmed)"
        case .missingAuthToken:
            return "本机身份未就绪，无法鉴权"
        case .decodingFailed:
            return "响应数据解析失败"
        case .mediaPartUploadFailed(let part):
            return "第 \(part) 片上传失败"
        }
    }
}

public struct PairCreateResponse: Sendable, Codable, Equatable {
    public let code: String
    public let expires_at: Int64
}

public struct PairClaimResponse: Sendable, Codable, Equatable {
    public let code: String
    public let mailbox_id: String
    public let payload_json: String
    public let expires_at_unix: Int64
}

public struct MediaInitResponse: Sendable, Codable, Equatable {
    public struct PartURL: Sendable, Codable, Equatable {
        public let part_number: Int
        public let url: String
        public let content_length: Int64?

        public init(part_number: Int, url: String, content_length: Int64? = nil) {
            self.part_number = part_number
            self.url = url
            self.content_length = content_length
        }
    }

    public let blob_id: String
    public let upload_id: String
    public let object_key: String
    public let chunk_size: Int64
    public let part_count: Int
    public let expected_ciphertext_bytes: Int64?
    public let part_urls: [PartURL]
    public let expires_at: Int64
}

public struct MediaCompleteResponse: Sendable, Codable, Equatable {
    public let blob_id: String
    public let object_key: String
    public let completed: Bool
    public let claim_token: String?
    public let expires_at: Int64?
}

public struct MediaCompletedPart: Sendable, Codable, Equatable {
    public let part_number: Int
    public let etag: String

    public init(partNumber: Int, etag: String) {
        self.part_number = partNumber
        self.etag = etag
    }
}

/// 对接 EasyChat Go 盲化中转服务的完整 HTTP/HTTPS + WebSocket/WSS 客户端。
/// - `relaySession`：连接 VPS（配置 `pinnedCertSHA256` 时强制启用 TLS Certificate Pinning）；
/// - `r2Session`：直传/直下 Cloudflare R2 预签名 URL（始终走系统公网 CA 信任链，不套用 VPS Pin）。
public actor URLSessionRelayClient: RelayTransportClient {
    private let r2Session: URLSession
    private var relaySession: URLSession
    private var pinnedDelegate: PinnedTLSSessionDelegate?
    private var baseURLString: String
    private var pinnedCertSHA256: String?
    private var identity: LocalIdentitySecrets?
    private var bearerToken: String?
    private var tokenExpiresAt: Date?
    private var wsTask: URLSessionWebSocketTask?
    private var wsGeneration: UInt64 = 0

    public init(baseURLString: String, session: URLSession? = nil, pinnedCertSHA256: String? = nil) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let effectiveR2Session = session ?? Self.makeDefaultR2Session()
        self.r2Session = effectiveR2Session
        let cleaned = Self.cleanPin(pinnedCertSHA256)
        self.pinnedCertSHA256 = cleaned
        let built = Self.makeRelaySession(base: effectiveR2Session, pin: cleaned)
        self.relaySession = built.session
        self.pinnedDelegate = built.delegate
    }

    private static func makeDefaultR2Session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = true
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }

    public func configure(baseURLString: String, identity: LocalIdentitySecrets?, pinnedCertSHA256: String? = nil) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedPin = Self.cleanPin(pinnedCertSHA256)
        if cleanedPin != self.pinnedCertSHA256 {
            self.pinnedCertSHA256 = cleanedPin
            let built = Self.makeRelaySession(base: r2Session, pin: cleanedPin)
            self.relaySession = built.session
            self.pinnedDelegate = built.delegate
        } else {
            self.pinnedDelegate?.clearRejectionReason()
        }
        self.identity = identity
        self.bearerToken = nil
        self.tokenExpiresAt = nil
    }

    private static func cleanPin(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let norm = PinnedTLSSessionDelegate.normalizeHex(raw)
        return norm.isEmpty ? nil : norm
    }

    private static func makeRelaySession(base: URLSession, pin: String?) -> (session: URLSession, delegate: PinnedTLSSessionDelegate?) {
        guard let pin, !pin.isEmpty else {
            return (base, nil)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        let delegate = PinnedTLSSessionDelegate(pinnedCertSHA256: pin)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        return (session, delegate)
    }

    /// 校验中转节点 URL 传输安全策略：
    /// - `https` / `wss`：允许（公网裸 IP 自签名由 `PinnedTLSSessionDelegate` 做 SHA-256 证书固定）。
    /// - `http` / `ws`：仅允许本机/RFC1918 局域网与 `.local` 调试地址，禁止向公网发起明文请求。
    public static func isAllowedRelayURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        switch scheme {
        case "https", "wss":
            return true
        case "http", "ws":
            return isLocalOrPrivateHost(host)
        default:
            return false
        }
    }

    private static func isLocalOrPrivateHost(_ host: String) -> Bool {
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if stripped == "localhost" || stripped == "127.0.0.1" || stripped == "::1" || stripped.hasSuffix(".local") {
            return true
        }
        let octets = stripped.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        let a = octets[0], b = octets[1]
        if a == 10 || a == 127 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        return false
    }

    public func checkHealth() async -> RelayNodeStatus {
        guard let url = URL(string: baseURLString + "/healthz") else {
            return RelayNodeStatus(serverURL: baseURLString, isReachable: false, lastError: "中转地址格式无效")
        }
        guard Self.isAllowedRelayURL(url) else {
            return RelayNodeStatus(
                serverURL: baseURLString,
                isReachable: false,
                lastError: "公网中转节点必须使用 HTTPS，禁止明文 HTTP"
            )
        }
        pinnedDelegate?.clearRejectionReason()
        let start = Date()
        do {
            let (data, resp) = try await relaySession.data(from: url)
            let latency = Int((Date().timeIntervalSince(start) * 1000).rounded())
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                return RelayNodeStatus(
                    serverURL: baseURLString,
                    isReachable: false,
                    latencyMs: latency,
                    lastCheckedAt: Date(),
                    lastError: "服务端返回 HTTP \(code)"
                )
            }
            struct HealthPayload: Decodable {
                let pending_envelopes: Int64
                let max_ttl_seconds: Int64
                let r2_bucket: String?
            }
            let decoded = try? JSONDecoder().decode(HealthPayload.self, from: data)
            return RelayNodeStatus(
                serverURL: baseURLString,
                isReachable: true,
                latencyMs: max(1, latency),
                pendingEnvelopes: decoded?.pending_envelopes ?? 0,
                maxTTLSeconds: decoded?.max_ttl_seconds ?? Int64(EasyChatLimits.maxServerTTLSeconds),
                r2Bucket: decoded?.r2_bucket ?? EasyChatLimits.r2BucketName,
                lastCheckedAt: Date(),
                lastError: nil
            )
        } catch {
            let nsErr = error as NSError
            let reason: String
            if let rejection = pinnedDelegate?.lastRejectionReason, !rejection.isEmpty {
                reason = rejection
            } else if baseURLString.lowercased().hasPrefix("https://") && pinnedCertSHA256 == nil {
                reason = "自签名 HTTPS 节点请填写 64 位 SHA-256 指纹（\(error.localizedDescription)）"
            } else {
                reason = "\(error.localizedDescription)（\(nsErr.domain) \(nsErr.code)）"
            }
            return RelayNodeStatus(
                serverURL: baseURLString,
                isReachable: false,
                lastCheckedAt: Date(),
                lastError: reason
            )
        }
    }

    public func ensureAuthenticated() async throws -> String {
        if let token = bearerToken, let exp = tokenExpiresAt, exp.timeIntervalSinceNow > 60 {
            return token
        }
        guard let identity else {
            throw RelayClientError.missingAuthToken
        }

        struct ChallengeReq: Encodable {
            let mailbox_id: String
            let ed25519_pub: String
        }
        struct ChallengeResp: Decodable {
            let challenge_id: String
            let nonce: String
        }
        let pubB64 = identity.identity.identityPublicKey.base64EncodedString()
        let ch: ChallengeResp = try await requestJSON(
            method: "POST",
            path: "/v1/auth/challenge",
            body: ChallengeReq(mailbox_id: identity.identity.mailboxID, ed25519_pub: pubB64),
            authenticated: false
        )
        guard let nonce = Data(base64Encoded: ch.nonce) else {
            throw RelayClientError.decodingFailed
        }
        let sig = try IdentityKeyGenerator.signChallenge(nonce: nonce, privateKeyRaw: identity.ed25519PrivateKey)

        struct VerifyReq: Encodable {
            let challenge_id: String
            let mailbox_id: String
            let ed25519_pub: String
            let signature: String
        }
        struct VerifyResp: Decodable {
            let token: String
            let expires_at: Int64
        }
        let verify: VerifyResp = try await requestJSON(
            method: "POST",
            path: "/v1/auth/verify",
            body: VerifyReq(
                challenge_id: ch.challenge_id,
                mailbox_id: identity.identity.mailboxID,
                ed25519_pub: pubB64,
                signature: sig.base64EncodedString()
            ),
            authenticated: false
        )
        bearerToken = verify.token
        tokenExpiresAt = Date(timeIntervalSince1970: TimeInterval(verify.expires_at))
        return verify.token
    }

    // MARK: - 临时连接码与 Delivery Token

    public func createPairCode(payload: PairingPayload) async throws -> PairCreateResponse {
        let payloadData = try JSONEncoder().encode(payload)
        let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"
        struct Req: Encodable { let payload_json: String }
        return try await requestJSON(method: "POST", path: "/v1/pair/create", body: Req(payload_json: payloadJSON))
    }

    public func claimPairCode(_ code: String) async throws -> PairingPayload {
        struct Req: Encodable { let code: String }
        let resp: PairClaimResponse = try await requestJSON(method: "POST", path: "/v1/pair/claim", body: Req(code: code))
        guard let data = resp.payload_json.data(using: .utf8) else {
            throw RelayClientError.decodingFailed
        }
        return try JSONDecoder().decode(PairingPayload.self, from: data)
    }

    public func registerDeliveryToken(_ token: String) async throws -> String {
        struct Req: Encodable { let token: String }
        struct Resp: Decodable { let token_hash: String }
        let resp: Resp = try await requestJSON(method: "POST", path: "/v1/delivery-tokens", body: Req(token: token))
        return resp.token_hash
    }

    // MARK: - Signal PQXDH PreKey Bundles（含 Kyber1024）

    public func upsertPreKeyBundle(
        _ bundle: SignalPreKeyBundle,
        oneTimePreKeys: [(id: Int64, publicKey: Data)]
    ) async throws {
        struct OTPK: Encodable {
            let id: Int64
            let public_key: String
        }
        struct Req: Encodable {
            let registration_id: UInt32
            let identity_pub: String
            let signed_prekey_id: Int64
            let signed_prekey: String
            let signed_prekey_sig: String
            let one_time_prekeys: [OTPK]
            let kyber_prekey_id: UInt32
            let kyber_prekey: String
            let kyber_prekey_sig: String
        }
        struct Resp: Decodable { let ok: Bool }
        let req = Req(
            registration_id: bundle.registrationID,
            identity_pub: bundle.identityPublicKey.base64EncodedString(),
            signed_prekey_id: bundle.signedPreKeyID,
            signed_prekey: bundle.signedPreKey.base64EncodedString(),
            signed_prekey_sig: bundle.signedPreKeySignature.base64EncodedString(),
            one_time_prekeys: oneTimePreKeys.map { OTPK(id: $0.id, public_key: $0.publicKey.base64EncodedString()) },
            kyber_prekey_id: bundle.kyberPreKeyID ?? 0,
            kyber_prekey: bundle.kyberPreKey?.base64EncodedString() ?? "",
            kyber_prekey_sig: bundle.kyberPreKeySignature?.base64EncodedString() ?? ""
        )
        let _: Resp = try await requestJSON(method: "POST", path: "/v1/prekeys", body: req)
    }

    public func popPreKeyBundle(mailboxID: String) async throws -> SignalPreKeyBundle {
        struct Resp: Decodable {
            let mailbox_id: String
            let registration_id: UInt32?
            let identity_pub: String
            let signed_prekey_id: Int64
            let signed_prekey: String
            let signed_prekey_sig: String
            let one_time_prekey_id: Int64?
            let one_time_prekey: String?
            let kyber_prekey_id: UInt32?
            let kyber_prekey: String?
            let kyber_prekey_sig: String?
        }
        let resp: Resp = try await requestJSON(
            method: "GET",
            path: "/v1/prekeys/\(mailboxID)",
            body: Optional<String>.none
        )
        guard let idPub = Data(base64Encoded: resp.identity_pub),
              let spk = Data(base64Encoded: resp.signed_prekey),
              let spkSig = Data(base64Encoded: resp.signed_prekey_sig) else {
            throw RelayClientError.decodingFailed
        }
        let otpk = resp.one_time_prekey.flatMap { $0.isEmpty ? nil : Data(base64Encoded: $0) }
        let kyber = resp.kyber_prekey.flatMap { $0.isEmpty ? nil : Data(base64Encoded: $0) }
        let kyberSig = resp.kyber_prekey_sig.flatMap { $0.isEmpty ? nil : Data(base64Encoded: $0) }
        return SignalPreKeyBundle(
            mailboxID: resp.mailbox_id,
            registrationID: resp.registration_id ?? 1,
            identityPublicKey: idPub,
            signedPreKeyID: resp.signed_prekey_id,
            signedPreKey: spk,
            signedPreKeySignature: spkSig,
            oneTimePreKeyID: resp.one_time_prekey_id,
            oneTimePreKey: otpk,
            kyberPreKeyID: resp.kyber_prekey_id,
            kyberPreKey: kyber,
            kyberPreKeySignature: kyberSig
        )
    }

    // MARK: - RelayTransportClient

    public func sendEnvelope(_ envelope: RelayEnvelope, deliveryToken: String) async throws -> RelayAckResult {
        struct Req: Encodable {
            let msg_id: String
            let recipient_mailbox_id: String
            let sender_mailbox_id: String
            let delivery_token: String
            let message_type: Int
            let ciphertext: String
            let attachment_key: String
            let attachment_claim_token: String
        }
        struct Resp: Decodable {
            let msg_id: String
            let inbox_seq: Int64
            let duplicate: Bool
        }
        let resp: Resp = try await requestJSON(
            method: "POST",
            path: "/v1/messages",
            body: Req(
                msg_id: envelope.msgID,
                recipient_mailbox_id: envelope.recipientMailboxID,
                sender_mailbox_id: envelope.senderMailboxID,
                delivery_token: deliveryToken,
                message_type: envelope.messageType.rawValue,
                ciphertext: envelope.ciphertext.base64EncodedString(),
                attachment_key: envelope.attachmentKey ?? "",
                attachment_claim_token: envelope.attachmentClaimToken ?? ""
            ),
            authenticated: false
        )
        return RelayAckResult(msgID: resp.msg_id, inboxSeq: resp.inbox_seq, duplicate: resp.duplicate)
    }

    public func pullSince(afterSeq: Int64, limit: Int) async throws -> [RelayEnvelope] {
        struct WireEnvelope: Decodable {
            let inbox_seq: Int64
            let msg_id: String
            let recipient_mailbox_id: String
            let sender_mailbox_id: String?
            let message_type: Int
            let ciphertext: String
            let attachment_key: String?
            let created_at_unix: Int64
            let expires_at_unix: Int64
        }
        struct PullResp: Decodable {
            let envelopes: [WireEnvelope]
        }
        let resp: PullResp = try await requestJSON(
            method: "GET",
            path: "/v1/messages?after_seq=\(afterSeq)&limit=\(limit)",
            body: Optional<String>.none
        )
        return resp.envelopes.compactMap { w in
            guard let ct = Data(base64Encoded: w.ciphertext) else { return nil }
            return RelayEnvelope(
                msgID: w.msg_id,
                recipientMailboxID: w.recipient_mailbox_id,
                senderMailboxID: w.sender_mailbox_id ?? "",
                messageType: CipherMessageType(rawValue: w.message_type) ?? .unspecified,
                ciphertext: ct,
                attachmentKey: w.attachment_key,
                inboxSeq: w.inbox_seq,
                createdAtUnix: w.created_at_unix,
                expiresAtUnix: w.expires_at_unix
            )
        }
    }

    public func ackAndDestroy(inboxSeq: Int64, msgID: String) async throws {
        struct Req: Encodable {
            let inbox_seq: Int64
            let msg_id: String
        }
        struct Resp: Decodable { let destroyed: Bool }
        let _: Resp = try await requestJSON(
            method: "POST",
            path: "/v1/messages/ack",
            body: Req(inbox_seq: inboxSeq, msg_id: msgID)
        )
    }

    // MARK: - R2 10MB 分片预签名直传

    public func initMediaUpload(kind: MediaKind, sizeBytes: Int64) async throws -> MediaInitResponse {
        _ = try validateMediaQuota(kind: kind, sizeBytes: sizeBytes)
        struct Req: Encodable {
            let kind: String
            let size_bytes: Int64
        }
        return try await requestJSON(
            method: "POST",
            path: "/v1/media/init",
            body: Req(kind: kind.rawValue, size_bytes: sizeBytes)
        )
    }

    private func makeR2Request(url: URL, method: String, timeout: TimeInterval = 120) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if #available(iOS 15.0, macOS 12.0, *) {
            req.assumesHTTP3Capable = false
        }
        return req
    }

    private static func isRetryableTransportError(_ error: Error) -> Bool {
        guard let urlErr = error as? URLError else { return false }
        switch urlErr.code {
        case .secureConnectionFailed,
             .networkConnectionLost,
             .timedOut,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .dataNotAllowed,
             .callIsActive,
             .internationalRoamingOff,
             .badServerResponse:
            return true
        default:
            return false
        }
    }

    private static func isRetryableHTTPStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || (500...599).contains(code)
    }

    private func performR2DataWithRetry(_ request: URLRequest, maxAttempts: Int = 3) async throws -> (Data, HTTPURLResponse) {
        let attempts = max(1, maxAttempts)
        var lastError: Error?
        for attempt in 1...attempts {
            do {
                let (data, resp) = try await r2Session.data(for: request)
                guard let http = resp as? HTTPURLResponse else {
                    throw RelayClientError.httpStatus(0, "invalid R2 response")
                }
                if Self.isRetryableHTTPStatus(http.statusCode), attempt < attempts {
                    let delaySeconds = UInt64(1 << (attempt - 1))
                    try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                    continue
                }
                return (data, http)
            } catch {
                lastError = error
                if Self.isRetryableTransportError(error), attempt < attempts {
                    let delaySeconds = UInt64(1 << (attempt - 1))
                    try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? RelayClientError.httpStatus(0, "R2 request failed")
    }

    private static func parseContentRange(_ headerValue: String?) -> (start: Int, end: Int, total: Int)? {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        guard lower.hasPrefix("bytes ") else { return nil }
        let spec = raw.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let slashParts = spec.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2, let total = Int(slashParts[1]), total >= 0 else {
            return nil
        }
        let bounds = slashParts[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2,
              let start = Int(bounds[0]),
              let end = Int(bounds[1]),
              start >= 0,
              end >= start else {
            return nil
        }
        return (start, end, total)
    }

    public func uploadEncryptedPart(urlString: String, data: Data, partNumber: Int) async throws -> MediaCompletedPart {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            throw RelayClientError.invalidURL
        }
        var req = makeR2Request(url: url, method: "PUT", timeout: 120)
        req.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        req.httpBody = data
        // 使用系统公网 CA 信任链直传 Cloudflare R2，不套用 VPS 自签名 Pin
        let (_, http) = try await performR2DataWithRetry(req)
        guard (200..<300).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, "R2 part \(partNumber) upload failed")
        }
        let rawETag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let etag = rawETag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return MediaCompletedPart(partNumber: partNumber, etag: etag)
    }

    /// 流式分片直传 R2：仅提取当前分片字节区间至临时文件并通过 `upload(for:fromFile:)` 上传，完成后自动删除临时分片。
    public func uploadEncryptedPart(
        urlString: String,
        fileURL: URL,
        offset: UInt64,
        length: Int,
        partNumber: Int
    ) async throws -> MediaCompletedPart {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https", length > 0 else {
            throw RelayClientError.invalidURL
        }
        let fm = FileManager.default
        let partFileURL = fm.temporaryDirectory.appendingPathComponent("easychat-part-\(UUID().uuidString).bin")
        defer { try? fm.removeItem(at: partFileURL) }
        try Self.copyByteRange(from: fileURL, offset: offset, length: length, to: partFileURL)

        var req = makeR2Request(url: url, method: "PUT", timeout: 180)
        req.setValue("\(length)", forHTTPHeaderField: "Content-Length")
        let http = try await performR2UploadWithRetry(req, fromFile: partFileURL)
        guard (200..<300).contains(http.statusCode) else {
            throw RelayClientError.httpStatus(http.statusCode, "R2 part \(partNumber) upload failed")
        }
        let rawETag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let etag = rawETag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return MediaCompletedPart(partNumber: partNumber, etag: etag)
    }

    private func performR2UploadWithRetry(_ request: URLRequest, fromFile fileURL: URL, maxAttempts: Int = 3) async throws -> HTTPURLResponse {
        let attempts = max(1, maxAttempts)
        var lastError: Error?
        for attempt in 1...attempts {
            do {
                let (_, resp) = try await r2Session.upload(for: request, fromFile: fileURL)
                guard let http = resp as? HTTPURLResponse else {
                    throw RelayClientError.httpStatus(0, "invalid R2 response")
                }
                if Self.isRetryableHTTPStatus(http.statusCode), attempt < attempts {
                    let delaySeconds = UInt64(1 << (attempt - 1))
                    try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                    continue
                }
                return http
            } catch {
                lastError = error
                if Self.isRetryableTransportError(error), attempt < attempts {
                    let delaySeconds = UInt64(1 << (attempt - 1))
                    try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? RelayClientError.httpStatus(0, "R2 upload failed")
    }

    private static func copyByteRange(from sourceURL: URL, offset: UInt64, length: Int, to destinationURL: URL) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw RelayClientError.mediaPartUploadFailed(0)
        }
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }
        try inHandle.seek(toOffset: offset)

        let bufferSize = 1024 * 1024
        var remaining = length
        while remaining > 0 {
            let toRead = min(bufferSize, remaining)
            guard let chunk = try inHandle.read(upToCount: toRead), !chunk.isEmpty else {
                throw RelayClientError.mediaPartUploadFailed(0)
            }
            try outHandle.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    public func presignDownload(blobID: String) async throws -> String {
        struct Resp: Decodable { let download_url: String }
        let resp: Resp = try await requestJSON(
            method: "GET",
            path: "/v1/media/download?blob_id=\(blobID)",
            body: Optional<String>.none
        )
        return resp.download_url
    }

    /// 流式 Range 分段下载密文至本地临时文件，严格限制最大写入字节数，失败或取消自动删临时文件。
    public func downloadEncryptedObject(
        from urlString: String,
        to destinationURL: URL,
        expectedMaxBytes: Int64,
        rangeChunkSize: Int = 8 * 1024 * 1024
    ) async throws -> Int64 {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https", expectedMaxBytes > 0 else {
            throw RelayClientError.invalidURL
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw RelayClientError.httpStatus(0, "cannot create temp download file")
        }

        do {
            let chunkSize = max(1, rangeChunkSize)
            let outHandle = try FileHandle(forWritingTo: destinationURL)
            defer { try? outHandle.close() }

            var firstReq = makeR2Request(url: url, method: "GET", timeout: 120)
            firstReq.setValue("bytes=0-\(chunkSize - 1)", forHTTPHeaderField: "Range")
            let (firstData, firstHTTP) = try await performR2DataWithRetry(firstReq)

            if firstHTTP.statusCode == 200 {
                guard Int64(firstData.count) <= expectedMaxBytes else {
                    throw RelayClientError.httpStatus(413, "downloaded object exceeds expected size")
                }
                try outHandle.write(contentsOf: firstData)
                return Int64(firstData.count)
            }
            if firstHTTP.statusCode == 416 {
                let fullReq = makeR2Request(url: url, method: "GET", timeout: 120)
                let (fullData, fullHTTP) = try await performR2DataWithRetry(fullReq)
                guard (200..<300).contains(fullHTTP.statusCode), Int64(fullData.count) <= expectedMaxBytes else {
                    throw RelayClientError.httpStatus(fullHTTP.statusCode, "R2 download failed or exceeded limit")
                }
                try outHandle.write(contentsOf: fullData)
                return Int64(fullData.count)
            }
            guard firstHTTP.statusCode == 206 else {
                throw RelayClientError.httpStatus(firstHTTP.statusCode, "R2 download failed")
            }

            guard let range = Self.parseContentRange(firstHTTP.value(forHTTPHeaderField: "Content-Range")) else {
                guard Int64(firstData.count) <= expectedMaxBytes else {
                    throw RelayClientError.httpStatus(413, "downloaded object exceeds expected size")
                }
                try outHandle.write(contentsOf: firstData)
                return Int64(firstData.count)
            }
            guard Int64(range.total) <= expectedMaxBytes else {
                throw RelayClientError.httpStatus(413, "remote object exceeds expected size")
            }
            try outHandle.write(contentsOf: firstData)
            var written = Int64(firstData.count)
            var offset = range.start + firstData.count

            while offset < range.total {
                try Task.checkCancellation()
                let nextEnd = min(offset + chunkSize - 1, range.total - 1)
                var partReq = makeR2Request(url: url, method: "GET", timeout: 120)
                partReq.setValue("bytes=\(offset)-\(nextEnd)", forHTTPHeaderField: "Range")
                let (partData, partHTTP) = try await performR2DataWithRetry(partReq)
                guard partHTTP.statusCode == 206 || partHTTP.statusCode == 200 else {
                    throw RelayClientError.httpStatus(partHTTP.statusCode, "R2 range download failed at offset \(offset)")
                }
                if partHTTP.statusCode == 200 {
                    guard Int64(partData.count) <= expectedMaxBytes else {
                        throw RelayClientError.httpStatus(413, "downloaded object exceeds expected size")
                    }
                    try outHandle.truncate(atOffset: 0)
                    try outHandle.seek(toOffset: 0)
                    try outHandle.write(contentsOf: partData)
                    return Int64(partData.count)
                }
                guard !partData.isEmpty else {
                    throw RelayClientError.httpStatus(206, "R2 range download returned empty body at offset \(offset)")
                }
                written += Int64(partData.count)
                guard written <= expectedMaxBytes else {
                    throw RelayClientError.httpStatus(413, "downloaded object exceeds expected size")
                }
                try outHandle.write(contentsOf: partData)
                offset += partData.count
            }
            guard written == Int64(range.total) else {
                throw RelayClientError.httpStatus(206, "R2 download length mismatch (\(written)/\(range.total))")
            }
            return written
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    public func downloadEncryptedObject(
        from urlString: String,
        rangeChunkSize: Int = 8 * 1024 * 1024
    ) async throws -> Data {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            throw RelayClientError.invalidURL
        }
        let chunkSize = max(1, rangeChunkSize)

        // 使用系统公网 CA 信任链从 Cloudflare R2 按 Range 分段直下密文（每段独立重试）
        var firstReq = makeR2Request(url: url, method: "GET", timeout: 120)
        firstReq.setValue("bytes=0-\(chunkSize - 1)", forHTTPHeaderField: "Range")
        let (firstData, firstHTTP) = try await performR2DataWithRetry(firstReq)

        if firstHTTP.statusCode == 200 {
            return firstData
        }
        if firstHTTP.statusCode == 416 {
            let fullReq = makeR2Request(url: url, method: "GET", timeout: 120)
            let (fullData, fullHTTP) = try await performR2DataWithRetry(fullReq)
            guard (200..<300).contains(fullHTTP.statusCode) else {
                throw RelayClientError.httpStatus(fullHTTP.statusCode, "R2 download failed")
            }
            return fullData
        }
        guard firstHTTP.statusCode == 206 else {
            throw RelayClientError.httpStatus(firstHTTP.statusCode, "R2 download failed")
        }

        guard let range = Self.parseContentRange(firstHTTP.value(forHTTPHeaderField: "Content-Range")) else {
            return firstData
        }
        if range.end + 1 >= range.total {
            return firstData
        }

        var combined = Data(capacity: range.total)
        combined.append(firstData)
        var offset = range.start + firstData.count

        while offset < range.total {
            let nextEnd = min(offset + chunkSize - 1, range.total - 1)
            var partReq = makeR2Request(url: url, method: "GET", timeout: 120)
            partReq.setValue("bytes=\(offset)-\(nextEnd)", forHTTPHeaderField: "Range")
            let (partData, partHTTP) = try await performR2DataWithRetry(partReq)
            guard partHTTP.statusCode == 206 || partHTTP.statusCode == 200 else {
                throw RelayClientError.httpStatus(partHTTP.statusCode, "R2 range download failed at offset \(offset)")
            }
            if partHTTP.statusCode == 200 {
                return partData
            }
            guard !partData.isEmpty else {
                throw RelayClientError.httpStatus(206, "R2 range download returned empty body at offset \(offset)")
            }
            combined.append(partData)
            offset += partData.count
        }
        guard combined.count == range.total else {
            throw RelayClientError.httpStatus(206, "R2 download length mismatch (\(combined.count)/\(range.total))")
        }
        return combined
    }

    public func completeMediaUpload(blobID: String, uploadID: String, parts: [MediaCompletedPart]) async throws -> MediaCompleteResponse {
        struct Req: Encodable {
            let blob_id: String
            let upload_id: String
            let parts: [MediaCompletedPart]
            let recover_claim: Bool
        }
        // 仅重试合并；响应丢失时请求轮换尚未绑定的凭证，不重新上传分片。
        let delays = [500, 1500, 4000, 8000]
        for attempt in 0...delays.count {
            try Task.checkCancellation()
            do {
                let response: MediaCompleteResponse = try await requestJSON(
                    method: "POST", path: "/v1/media/complete",
                    body: Req(blob_id: blobID, upload_id: uploadID, parts: parts, recover_claim: attempt > 0)
                )
                guard response.completed, response.blob_id == blobID,
                      let token = response.claim_token, !token.isEmpty else { throw RelayClientError.decodingFailed }
                return response
            } catch {
                guard attempt < delays.count else { throw error }
                switch error {
                case let failure as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed].contains(failure.code):
                    break
                case RelayClientError.httpStatus(let status, _) where status >= 500:
                    break
                case RelayClientError.decodingFailed:
                    break
                default: throw error
                }
                try await Task.sleep(for: .milliseconds(delays[attempt]))
            }
        }
        throw RelayClientError.decodingFailed
    }

    public func abortMediaUpload(blobID: String, uploadID: String) async throws {
        struct Req: Encodable {
            let blob_id: String
            let upload_id: String
        }
        struct Resp: Decodable { let aborted: Bool }
        let _: Resp = try await requestJSON(
            method: "POST",
            path: "/v1/media/abort",
            body: Req(blob_id: blobID, upload_id: uploadID)
        )
    }

    // MARK: - WebSocket 实时推送

    public func connectWebSocket(
        onEnvelope: @Sendable @escaping (RelayEnvelope) async -> Void,
        onDisconnect: (@Sendable () async -> Void)? = nil
    ) async throws {
        disconnectWebSocket()
        let generation = wsGeneration
        let token = try await ensureAuthenticated()
        guard generation == wsGeneration else { return }
        let wsBase = baseURLString
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let url = URL(string: "\(wsBase)/v1/ws?token=\(token)") else {
            throw RelayClientError.invalidURL
        }
        guard Self.isAllowedRelayURL(url) else {
            throw RelayClientError.httpStatus(0, "公网中转节点必须使用 HTTPS，禁止明文 HTTP")
        }
        let task = relaySession.webSocketTask(with: url)
        wsTask = task
        task.resume()

        Task {
            await self.listenLoop(
                task: task,
                generation: generation,
                onEnvelope: onEnvelope,
                onDisconnect: onDisconnect
            )
        }
    }

    public func disconnectWebSocket() {
        wsGeneration &+= 1
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
    }

    private func listenLoop(
        task: URLSessionWebSocketTask,
        generation: UInt64,
        onEnvelope: @Sendable @escaping (RelayEnvelope) async -> Void,
        onDisconnect: (@Sendable () async -> Void)?
    ) async {
        struct PushFrame: Decodable {
            struct WireEnvelope: Decodable {
                let inbox_seq: Int64
                let msg_id: String
                let recipient_mailbox_id: String
                let sender_mailbox_id: String?
                let message_type: Int
                let ciphertext: String
                let attachment_key: String?
                let created_at_unix: Int64
                let expires_at_unix: Int64
            }
            let type: String
            let envelope: WireEnvelope?
        }

        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                let data: Data?
                switch msg {
                case .string(let s): data = s.data(using: .utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                guard let data,
                      let frame = try? JSONDecoder().decode(PushFrame.self, from: data),
                      frame.type == "push",
                      let w = frame.envelope,
                      let ct = Data(base64Encoded: w.ciphertext) else {
                    continue
                }
                let env = RelayEnvelope(
                    msgID: w.msg_id,
                    recipientMailboxID: w.recipient_mailbox_id,
                    senderMailboxID: w.sender_mailbox_id ?? "",
                    messageType: CipherMessageType(rawValue: w.message_type) ?? .unspecified,
                    ciphertext: ct,
                    attachmentKey: w.attachment_key,
                    inboxSeq: w.inbox_seq,
                    createdAtUnix: w.created_at_unix,
                    expiresAtUnix: w.expires_at_unix
                )
                guard generation == wsGeneration else { return }
                await onEnvelope(env)
            } catch {
                break
            }
        }

        if !Task.isCancelled && generation == self.wsGeneration {
            await onDisconnect?()
        }
    }

    // MARK: - 通用 JSON 请求

    private func requestJSON<Req: Encodable, Resp: Decodable>(
        method: String,
        path: String,
        body: Req?,
        authenticated: Bool = true
    ) async throws -> Resp {
        guard let url = URL(string: baseURLString + path) else {
            throw RelayClientError.invalidURL
        }
        guard Self.isAllowedRelayURL(url) else {
            throw RelayClientError.httpStatus(0, "公网中转节点必须使用 HTTPS，禁止明文 HTTP")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        if authenticated {
            let token = try await ensureAuthenticated()
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, resp) = try await relaySession.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw RelayClientError.httpStatus(0, "invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw RelayClientError.httpStatus(http.statusCode, message)
        }
        do {
            return try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw RelayClientError.decodingFailed
        }
    }
}
