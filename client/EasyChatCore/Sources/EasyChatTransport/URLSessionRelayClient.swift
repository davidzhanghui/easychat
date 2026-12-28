import EasyChatCrypto
import EasyChatDomain
import Foundation

public enum RelayClientError: Error, Sendable, Equatable {
    case invalidURL
    case httpStatus(Int, String)
    case missingAuthToken
    case decodingFailed
    case mediaPartUploadFailed(Int)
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
    }

    public let blob_id: String
    public let upload_id: String
    public let object_key: String
    public let chunk_size: Int64
    public let part_count: Int
    public let part_urls: [PartURL]
    public let expires_at: Int64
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
    private var baseURLString: String
    private var pinnedCertSHA256: String?
    private var identity: LocalIdentitySecrets?
    private var bearerToken: String?
    private var tokenExpiresAt: Date?
    private var wsTask: URLSessionWebSocketTask?

    public init(baseURLString: String, session: URLSession = .shared, pinnedCertSHA256: String? = nil) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.r2Session = session
        self.pinnedCertSHA256 = Self.cleanPin(pinnedCertSHA256)
        self.relaySession = Self.makeRelaySession(base: session, pin: self.pinnedCertSHA256)
    }

    public func configure(baseURLString: String, identity: LocalIdentitySecrets?, pinnedCertSHA256: String? = nil) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedPin = Self.cleanPin(pinnedCertSHA256)
        if cleanedPin != self.pinnedCertSHA256 {
            self.pinnedCertSHA256 = cleanedPin
            self.relaySession = Self.makeRelaySession(base: r2Session, pin: cleanedPin)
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

    private static func makeRelaySession(base: URLSession, pin: String?) -> URLSession {
        guard let pin, !pin.isEmpty else {
            return base
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg, delegate: PinnedTLSSessionDelegate(pinnedCertSHA256: pin), delegateQueue: nil)
    }

    public func checkHealth() async -> RelayNodeStatus {
        guard let url = URL(string: baseURLString + "/healthz") else {
            return RelayNodeStatus(serverURL: baseURLString, isReachable: false)
        }
        let start = Date()
        do {
            let (data, resp) = try await relaySession.data(from: url)
            let latency = Int((Date().timeIntervalSince(start) * 1000).rounded())
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return RelayNodeStatus(serverURL: baseURLString, isReachable: false, latencyMs: latency, lastCheckedAt: Date())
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
                lastCheckedAt: Date()
            )
        } catch {
            return RelayNodeStatus(serverURL: baseURLString, isReachable: false, lastCheckedAt: Date())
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
                attachment_key: envelope.attachmentKey ?? ""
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

    public func uploadEncryptedPart(urlString: String, data: Data, partNumber: Int) async throws -> MediaCompletedPart {
        guard let url = URL(string: urlString) else {
            throw RelayClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 120
        req.httpBody = data
        // 使用系统公网 CA 信任链直传 Cloudflare R2，不套用 VPS 自签名 Pin
        let (_, resp) = try await r2Session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw RelayClientError.httpStatus(code, "R2 part \(partNumber) upload failed")
        }
        let rawETag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let etag = rawETag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return MediaCompletedPart(partNumber: partNumber, etag: etag)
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

    public func downloadEncryptedObject(from urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw RelayClientError.invalidURL
        }
        // 使用系统公网 CA 信任链从 Cloudflare R2 直下密文
        let (data, resp) = try await r2Session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw RelayClientError.httpStatus(code, "R2 download failed")
        }
        return data
    }

    public func completeMediaUpload(blobID: String, uploadID: String, parts: [MediaCompletedPart]) async throws -> String {
        struct Req: Encodable {
            let blob_id: String
            let upload_id: String
            let parts: [MediaCompletedPart]
        }
        struct Resp: Decodable { let object_key: String }
        let resp: Resp = try await requestJSON(
            method: "POST",
            path: "/v1/media/complete",
            body: Req(blob_id: blobID, upload_id: uploadID, parts: parts)
        )
        return resp.object_key
    }

    // MARK: - WebSocket 实时推送

    public func connectWebSocket(onEnvelope: @Sendable @escaping (RelayEnvelope) async -> Void) async throws {
        disconnectWebSocket()
        let token = try await ensureAuthenticated()
        let wsBase = baseURLString
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let url = URL(string: "\(wsBase)/v1/ws?token=\(token)") else {
            throw RelayClientError.invalidURL
        }
        let task = relaySession.webSocketTask(with: url)
        wsTask = task
        task.resume()

        Task {
            await self.listenLoop(task: task, onEnvelope: onEnvelope)
        }
    }

    public func disconnectWebSocket() {
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
    }

    private func listenLoop(task: URLSessionWebSocketTask, onEnvelope: @Sendable @escaping (RelayEnvelope) async -> Void) async {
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
                await onEnvelope(env)
            } catch {
                break
            }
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
