import Foundation

/// EasyChat（轻聊）全局硬约束常量，须与服务端 `internal/config` 严格一致。
public enum EasyChatLimits {
    /// 视频单文件上限：200 MiB。
    public static let maxVideoBytes: Int64 = 200 * 1024 * 1024
    /// 非视频文件上限：50 MiB。
    public static let maxNonVideoBytes: Int64 = 50 * 1024 * 1024
    /// Cloudflare R2 分片切片固定大小：10 MiB。
    public static let chunkSizeBytes: Int64 = 10 * 1024 * 1024
    /// 每个密文块的协议封装开销（4B length + 1B isFinal + 12B nonce + 16B GCM tag）。
    public static let chunkOverheadBytes: Int64 = 33
    /// 服务端密文与临时附件最长留存时间：48 小时（2 天）。
    public static let maxServerTTLSeconds: TimeInterval = 48 * 60 * 60
    /// Cloudflare R2 存储桶名称。
    public static let r2BucketName: String = "easychat"
    /// 固定集成的 libsignal 版本。
    public static let libsignalVersion: String = "v0.110.0"
}

public enum MediaKind: String, Sendable, Codable, Equatable {
    case image
    case audio
    case document
    case video

    public var maxAllowedBytes: Int64 {
        switch self {
        case .video:
            return EasyChatLimits.maxVideoBytes
        case .image, .audio, .document:
            return EasyChatLimits.maxNonVideoBytes
        }
    }
}

public enum MediaQuotaError: Error, Sendable, Equatable {
    case invalidSize(Int64)
    case quotaExceeded(kind: MediaKind, size: Int64, maxAllowed: Int64)
}

public func validateMediaQuota(kind: MediaKind, sizeBytes: Int64, chunkSize: Int64 = EasyChatLimits.chunkSizeBytes) throws -> Int {
    guard sizeBytes > 0, chunkSize > 0 else {
        throw MediaQuotaError.invalidSize(sizeBytes)
    }
    let maxAllowed = kind.maxAllowedBytes
    guard sizeBytes <= maxAllowed else {
        throw MediaQuotaError.quotaExceeded(kind: kind, size: sizeBytes, maxAllowed: maxAllowed)
    }
    let parts = (sizeBytes + chunkSize - 1) / chunkSize
    return Int(parts)
}

/// 按当前密文流协议计算预期密文总字节数（须与服务端 `media.ExpectedCiphertextSize` 一致）。
public func expectedCiphertextBytes(plaintextSize: Int64, chunkSize: Int64 = EasyChatLimits.chunkSizeBytes) -> Int64 {
    guard plaintextSize > 0, chunkSize > 0 else { return 0 }
    let parts = (plaintextSize + chunkSize - 1) / chunkSize
    return plaintextSize + parts * EasyChatLimits.chunkOverheadBytes
}

public enum MessageDeliveryState: String, Sendable, Codable, Equatable {
    case pending
    case sending
    case relayAccepted
    case delivered
    case failed
}

public enum CipherMessageType: Int, Sendable, Codable, Equatable {
    case unspecified = 0
    case preKeySignal = 1
    case signal = 2
    case pairHandshake = 3
}

public struct LocalIdentity: Sendable, Codable, Equatable {
    public let mailboxID: String
    public let displayName: String
    public let identityPublicKey: Data
    public let createdAt: Date

    public init(mailboxID: String, displayName: String, identityPublicKey: Data, createdAt: Date) {
        self.mailboxID = mailboxID
        self.displayName = displayName
        self.identityPublicKey = identityPublicKey
        self.createdAt = createdAt
    }
}

public struct Contact: Sendable, Codable, Equatable {
    public let mailboxID: String
    public let displayName: String
    public let identityPublicKey: Data
    public let deliveryToken: String

    public init(mailboxID: String, displayName: String, identityPublicKey: Data, deliveryToken: String) {
        self.mailboxID = mailboxID
        self.displayName = displayName
        self.identityPublicKey = identityPublicKey
        self.deliveryToken = deliveryToken
    }
}

public struct RelayEnvelope: Sendable, Codable, Equatable {
    public let msgID: String
    public let recipientMailboxID: String
    public let senderMailboxID: String
    public let messageType: CipherMessageType
    public let ciphertext: Data
    public let attachmentKey: String?
    public let attachmentClaimToken: String?
    public let inboxSeq: Int64
    public let createdAtUnix: Int64
    public let expiresAtUnix: Int64

    public init(
        msgID: String,
        recipientMailboxID: String,
        senderMailboxID: String,
        messageType: CipherMessageType,
        ciphertext: Data,
        attachmentKey: String? = nil,
        attachmentClaimToken: String? = nil,
        inboxSeq: Int64 = 0,
        createdAtUnix: Int64 = 0,
        expiresAtUnix: Int64 = 0
    ) {
        self.msgID = msgID
        self.recipientMailboxID = recipientMailboxID
        self.senderMailboxID = senderMailboxID
        self.messageType = messageType
        self.ciphertext = ciphertext
        self.attachmentKey = attachmentKey
        self.attachmentClaimToken = attachmentClaimToken
        self.inboxSeq = inboxSeq
        self.createdAtUnix = createdAtUnix
        self.expiresAtUnix = expiresAtUnix
    }
}

public struct AttachmentManifest: Sendable, Codable, Equatable {
    public let blobID: String
    public let kind: MediaKind
    public let fileName: String
    public let mimeType: String
    public let plaintextSize: Int64
    public let chunkSize: Int64
    public let partCount: Int
    public let fileKey: Data
    public let fileSHA256: Data

    public init(
        blobID: String,
        kind: MediaKind,
        fileName: String,
        mimeType: String,
        plaintextSize: Int64,
        chunkSize: Int64 = EasyChatLimits.chunkSizeBytes,
        partCount: Int,
        fileKey: Data,
        fileSHA256: Data
    ) {
        self.blobID = blobID
        self.kind = kind
        self.fileName = fileName
        self.mimeType = mimeType
        self.plaintextSize = plaintextSize
        self.chunkSize = chunkSize
        self.partCount = partCount
        self.fileKey = fileKey
        self.fileSHA256 = fileSHA256
    }
}
