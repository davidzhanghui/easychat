import Foundation

/// 附件本地与传输元数据（存于加密聊天记录内部，服务端永不可见明文）。
public struct AttachmentRecord: Sendable, Codable, Equatable, Hashable {
    public let blobID: String
    public let kind: MediaKind
    public let fileName: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let localRelativePath: String
    public let durationSeconds: Double?

    public init(
        blobID: String,
        kind: MediaKind,
        fileName: String,
        mimeType: String,
        sizeBytes: Int64,
        localRelativePath: String,
        durationSeconds: Double? = nil
    ) {
        self.blobID = blobID
        self.kind = kind
        self.fileName = fileName
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.localRelativePath = localRelativePath
        self.durationSeconds = durationSeconds
    }
}

/// 聊天消息明文载荷（经 E2EE 加密后才离开本机）。
public enum MessageContent: Sendable, Codable, Equatable {
    case text(String)
    case image(AttachmentRecord)
    case voice(AttachmentRecord)
    case video(AttachmentRecord)
    case document(AttachmentRecord)

    public var previewText: String {
        switch self {
        case .text(let value):
            return value
        case .image:
            return "[图片]"
        case .voice(let record):
            let secs = max(1, Int((record.durationSeconds ?? 1).rounded()))
            return "语音 0:\(String(format: "%02d", secs))"
        case .video(let record):
            return "[视频] \(record.fileName)"
        case .document(let record):
            return "[\(fileExtensionBadge(record.fileName))] \(record.fileName)"
        }
    }

    public var attachment: AttachmentRecord? {
        switch self {
        case .text:
            return nil
        case .image(let r), .voice(let r), .video(let r), .document(let r):
            return r
        }
    }

    public var storageCategory: StorageCategory {
        switch self {
        case .text:
            return .all
        case .image:
            return .image
        case .voice:
            return .audio
        case .video:
            return .video
        case .document:
            return .document
        }
    }
}

public func fileExtensionBadge(_ fileName: String) -> String {
    let ext = (fileName as NSString).pathExtension.uppercased()
    switch ext {
    case "MARKDOWN", "MD": return "MD"
    case "DOCX", "DOC": return "WORD"
    case "XLSX", "XLS": return "EXCEL"
    case "PPTX", "PPT": return "PPT"
    case "": return "FILE"
    default: return ext
    }
}

/// 本机存储筛选类别（对应 Stitch 设计稿：全部 / 图片 / 视频 / 语音 / 文档）。
public enum StorageCategory: String, CaseIterable, Sendable, Codable, Identifiable {
    case all
    case image
    case video
    case audio
    case document

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "全部"
        case .image: return "图片"
        case .video: return "视频"
        case .audio: return "语音"
        case .document: return "文档"
        }
    }
}

/// 本机存储按会话统计结果。
public struct ConversationStorageUsage: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let imageBytes: Int64
    public let videoBytes: Int64
    public let audioBytes: Int64
    public let documentBytes: Int64
    public let messageBytes: Int64

    public init(
        id: String,
        displayName: String,
        imageBytes: Int64 = 0,
        videoBytes: Int64 = 0,
        audioBytes: Int64 = 0,
        documentBytes: Int64 = 0,
        messageBytes: Int64 = 0
    ) {
        self.id = id
        self.displayName = displayName
        self.imageBytes = imageBytes
        self.videoBytes = videoBytes
        self.audioBytes = audioBytes
        self.documentBytes = documentBytes
        self.messageBytes = messageBytes
    }

    public func bytes(for category: StorageCategory) -> Int64 {
        switch category {
        case .all:
            return imageBytes + videoBytes + audioBytes + documentBytes + messageBytes
        case .image:
            return imageBytes
        case .video:
            return videoBytes
        case .audio:
            return audioBytes
        case .document:
            return documentBytes
        }
    }

    public var summaryText: String {
        var parts: [String] = []
        if imageBytes > 0 { parts.append("图 \(formatByteSize(imageBytes))") }
        if videoBytes > 0 { parts.append("视频 \(formatByteSize(videoBytes))") }
        if audioBytes > 0 { parts.append("语音 \(formatByteSize(audioBytes))") }
        if documentBytes > 0 { parts.append("文档 \(formatByteSize(documentBytes))") }
        if parts.isEmpty { return "仅文本消息" }
        return parts.joined(separator: " · ")
    }
}

public struct LocalVaultStats: Sendable, Equatable {
    public let totalBytes: Int64
    public let conversationCount: Int
    public let messageCount: Int
    public let vaultPathDisplay: String
    public let usages: [ConversationStorageUsage]

    public init(
        totalBytes: Int64,
        conversationCount: Int,
        messageCount: Int,
        vaultPathDisplay: String,
        usages: [ConversationStorageUsage]
    ) {
        self.totalBytes = totalBytes
        self.conversationCount = conversationCount
        self.messageCount = messageCount
        self.vaultPathDisplay = vaultPathDisplay
        self.usages = usages
    }
}

/// 节点健康状态（展示在 Stitch 状态胶囊与设置页）。
public struct RelayNodeStatus: Sendable, Equatable {
    public let serverURL: String
    public let isReachable: Bool
    public let latencyMs: Int?
    public let pendingEnvelopes: Int64
    public let maxTTLSeconds: Int64
    public let r2Bucket: String
    public let lastCheckedAt: Date?
    public let lastError: String?

    public init(
        serverURL: String,
        isReachable: Bool = false,
        latencyMs: Int? = nil,
        pendingEnvelopes: Int64 = 0,
        maxTTLSeconds: Int64 = Int64(EasyChatLimits.maxServerTTLSeconds),
        r2Bucket: String = EasyChatLimits.r2BucketName,
        lastCheckedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.serverURL = serverURL
        self.isReachable = isReachable
        self.latencyMs = latencyMs
        self.pendingEnvelopes = pendingEnvelopes
        self.maxTTLSeconds = maxTTLSeconds
        self.r2Bucket = r2Bucket
        self.lastCheckedAt = lastCheckedAt
        self.lastError = lastError
    }
}

/// 临时连接码配对交换载荷（双方首次握手交换公钥与投递凭证）。
public struct PairingPayload: Sendable, Codable, Equatable {
    public let mailboxID: String
    public let displayName: String
    public let ed25519PublicKey: Data
    public let keyAgreementPublicKey: Data
    public let deliveryToken: String

    public init(
        mailboxID: String,
        displayName: String,
        ed25519PublicKey: Data,
        keyAgreementPublicKey: Data,
        deliveryToken: String
    ) {
        self.mailboxID = mailboxID
        self.displayName = displayName
        self.ed25519PublicKey = ed25519PublicKey
        self.keyAgreementPublicKey = keyAgreementPublicKey
        self.deliveryToken = deliveryToken
    }
}

/// 本机完整身份材料（私钥仅保存在本机加密库与 Keychain 保护之下，永不上传）。
public struct LocalIdentitySecrets: Sendable, Codable, Equatable {
    public let identity: LocalIdentity
    public let ed25519PrivateKey: Data
    public let keyAgreementPrivateKey: Data
    public let keyAgreementPublicKey: Data

    public init(
        identity: LocalIdentity,
        ed25519PrivateKey: Data,
        keyAgreementPrivateKey: Data,
        keyAgreementPublicKey: Data
    ) {
        self.identity = identity
        self.ed25519PrivateKey = ed25519PrivateKey
        self.keyAgreementPrivateKey = keyAgreementPrivateKey
        self.keyAgreementPublicKey = keyAgreementPublicKey
    }
}

/// 联系人扩展元数据（支持对方 X25519 公钥用于建立前向安全棘轮）。
public struct ContactRecord: Sendable, Codable, Equatable, Identifiable {
    public var id: String { mailboxID }
    public let mailboxID: String
    public let displayName: String
    public let ed25519PublicKey: Data
    public let keyAgreementPublicKey: Data
    public let deliveryToken: String
    public let unreadCount: Int
    public let addedAt: Date

    public init(
        mailboxID: String,
        displayName: String,
        ed25519PublicKey: Data,
        keyAgreementPublicKey: Data,
        deliveryToken: String,
        unreadCount: Int = 0,
        addedAt: Date = Date()
    ) {
        self.mailboxID = mailboxID
        self.displayName = displayName
        self.ed25519PublicKey = ed25519PublicKey
        self.keyAgreementPublicKey = keyAgreementPublicKey
        self.deliveryToken = deliveryToken
        self.unreadCount = unreadCount
        self.addedAt = addedAt
    }

    public func asContact() -> Contact {
        Contact(
            mailboxID: mailboxID,
            displayName: displayName,
            identityPublicKey: ed25519PublicKey,
            deliveryToken: deliveryToken
        )
    }
}

/// 单条加密存储消息的业务视图模型（供 SwiftUI 直接渲染）。
public struct ChatMessage: Sendable, Codable, Equatable, Identifiable {
    public var id: String { msgID }
    public let msgID: String
    public let conversationID: String
    public let isOutgoing: Bool
    public let content: MessageContent
    public var state: MessageDeliveryState
    public let inboxSeq: Int64
    public let createdAt: Date

    public init(
        msgID: String,
        conversationID: String,
        isOutgoing: Bool,
        content: MessageContent,
        state: MessageDeliveryState,
        inboxSeq: Int64 = 0,
        createdAt: Date = Date()
    ) {
        self.msgID = msgID
        self.conversationID = conversationID
        self.isOutgoing = isOutgoing
        self.content = content
        self.state = state
        self.inboxSeq = inboxSeq
        self.createdAt = createdAt
    }
}

/// 跨设备加密迁移/备份载荷（打包为 `.ecbk` 文件或局域网近场直传）。
public struct BackupArchivePayload: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let identity: LocalIdentitySecrets
    public let contacts: [ContactRecord]
    public let messages: [ChatMessage]
    public let lastAckedSeq: Int64
    public let signalStateData: Data?
    public let attachmentDataBase64: [String: String]
    /// v3 新增：已从聊天列表删除（联系人保留）的会话。v2 备份缺省视为全部可见。
    public let hiddenConversationIDs: [String]?

    /// 当前导出版本；导入兼容 `supportedSchemaVersions`。
    public static let currentSchemaVersion = 3
    public static let supportedSchemaVersions: ClosedRange<Int> = 2...3

    public init(
        schemaVersion: Int = BackupArchivePayload.currentSchemaVersion,
        exportedAt: Date = Date(),
        identity: LocalIdentitySecrets,
        contacts: [ContactRecord],
        messages: [ChatMessage],
        lastAckedSeq: Int64,
        signalStateData: Data? = nil,
        attachmentDataBase64: [String: String] = [:],
        hiddenConversationIDs: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.identity = identity
        self.contacts = contacts
        self.messages = messages
        self.lastAckedSeq = lastAckedSeq
        self.signalStateData = signalStateData
        self.attachmentDataBase64 = attachmentDataBase64
        self.hiddenConversationIDs = hiddenConversationIDs
    }
}

/// 随端到端加密信封传输的附件解密清单（服务端永不可见明文、文件名与解密密钥）。
public struct WireAttachmentPayload: Sendable, Codable, Equatable {
    public let version: Int
    public let blobID: String
    public let kind: MediaKind
    public let fileName: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let durationSeconds: Double?
    public let fileKey: Data
    public let fileSHA256: Data
    public let chunkSize: Int64

    public init(
        version: Int = 1,
        blobID: String,
        kind: MediaKind,
        fileName: String,
        mimeType: String,
        sizeBytes: Int64,
        durationSeconds: Double? = nil,
        fileKey: Data,
        fileSHA256: Data,
        chunkSize: Int64 = EasyChatLimits.chunkSizeBytes
    ) {
        self.version = version
        self.blobID = blobID
        self.kind = kind
        self.fileName = fileName
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.durationSeconds = durationSeconds
        self.fileKey = fileKey
        self.fileSHA256 = fileSHA256
        self.chunkSize = chunkSize
    }
}

public func formatByteSize(_ bytes: Int64) -> String {
    if bytes <= 0 { return "0 KB" }
    let kb: Double = 1024
    let value = Double(bytes)
    if bytes < 1024 {
        let hundredths = Int(((value / kb) * 100.0).rounded(.toNearestOrAwayFromZero))
        if hundredths >= 100 { return "1 KB" }
        return String(format: "%.2f KB", Double(hundredths) / 100.0)
    }
    let roundedKB = Int64((value / kb).rounded(.toNearestOrAwayFromZero))
    if roundedKB < 1024 {
        return "\(roundedKB) KB"
    }
    let mb = kb * 1024
    let roundedMB = Int64((value / mb).rounded(.toNearestOrAwayFromZero))
    if roundedMB < 1024 {
        return "\(roundedMB) MB"
    }
    let gb = mb * 1024
    let roundedGB = Int64((value / gb).rounded(.toNearestOrAwayFromZero))
    return "\(roundedGB) GB"
}
