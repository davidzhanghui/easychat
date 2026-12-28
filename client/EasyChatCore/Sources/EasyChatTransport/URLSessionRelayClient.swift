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

    public func checkHealth() async -> RelayNodeStatus {
        guard let url = URL(string: baseURLString + "/healthz") else {
            return RelayNodeStatus(serverURL: baseURLString, isReachable: false, lastError: "中转地址格式无效")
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
        guard let url = URL(string: urlString) else {
            throw RelayClientError.invalidURL
        }
        var req = makeR2Request(url: url, method: "PUT", timeout: 120)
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

    public func presignDownload(blobID: String) async throws -> String {
        struct Resp: Decodable { let download_url: String }
        let resp: Resp = try await requestJSON(
            method: "GET",
            path: "/v1/media/download?blob_id=\(blobID)",
            body: Optional<String>.none
        )
        return resp.download_url
    }

    public func downloadEncryptedObject(
        from urlString: String,
        rangeChunkSize: Int = 8 * 1024 * 1024
    ) async throws -> Data {
        guard let url = URL(string: urlString) else {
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

    public func connectWebSocket(
        onEnvelope: @Sendable @escaping (RelayEnvelope) async -> Void,
        onDisconnect: (@Sendable () async -> Void)? = nil
    ) async throws {
        disconnectWebSocket()
        let generation = wsGeneration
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
