import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import Foundation

public struct RelayAckResult: Sendable, Equatable {
    public let msgID: String
    public let inboxSeq: Int64
    public let duplicate: Bool

    public init(msgID: String, inboxSeq: Int64, duplicate: Bool) {
        self.msgID = msgID
        self.inboxSeq = inboxSeq
        self.duplicate = duplicate
    }
}

public protocol RelayTransportClient: Sendable {
    func sendEnvelope(_ envelope: RelayEnvelope, deliveryToken: String) async throws -> RelayAckResult
    func pullSince(afterSeq: Int64, limit: Int) async throws -> [RelayEnvelope]
    func ackAndDestroy(inboxSeq: Int64, msgID: String) async throws
}

/// 不丢消息核心协调器：
/// - 发送侧：先落本地 Outbox，未收到 `RelayAck` 前保留在待重发队列，按 `msg_id` 幂等重试。
/// - 接收侧：先解密并事务写入本地数据库，**成功后再发送 `ClientAck`**；落盘失败绝不 ACK。
public actor ReliableDeliveryCoordinator {
    private let localMailboxID: String
    private let store: LocalMessageStore
    private let crypto: SignalSessionEngine
    private let transport: RelayTransportClient

    public init(
        localMailboxID: String,
        store: LocalMessageStore,
        crypto: SignalSessionEngine,
        transport: RelayTransportClient
    ) {
        self.localMailboxID = localMailboxID
        self.store = store
        self.crypto = crypto
        self.transport = transport
    }

    public func enqueueAndSend(msgID: String, plaintext: Data, to contact: Contact) async throws {
        let outgoing = StoredMessage(
            msgID: msgID,
            conversationID: contact.mailboxID,
            isOutgoing: true,
            plaintext: plaintext,
            state: .pending
        )
        try await store.saveOutgoing(outgoing)
        try await attemptSend(outgoing, to: contact)
    }

    public func retryPendingOutgoing(contacts: [String: Contact]) async {
        guard let pending = try? await store.pendingOutgoing() else { return }
        for msg in pending {
            guard let contact = contacts[msg.conversationID] else { continue }
            try? await attemptSend(msg, to: contact)
        }
    }

    private func attemptSend(_ msg: StoredMessage, to contact: Contact) async throws {
        try await store.updateState(msgID: msg.msgID, state: .sending)
        do {
            let cipher = try await crypto.encrypt(plaintext: msg.plaintext, for: contact.mailboxID)
            let env = RelayEnvelope(
                msgID: msg.msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: localMailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body
            )
            _ = try await transport.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await store.updateState(msgID: msg.msgID, state: .relayAccepted)
        } catch {
            try await store.updateState(msgID: msg.msgID, state: .failed)
            throw error
        }
    }

    /// 处理单条收到的密文：严格遵循「解密 -> 先本地落盘 -> 再发 ClientAck」。
    /// 返回 `true` 表示本次为新落盘消息，`false` 表示重复消息（仍补发 ACK 以清理服务端残余）。
    public func handleIncoming(_ env: RelayEnvelope) async throws -> Bool {
        let cipher = SignalCiphertext(type: env.messageType, body: env.ciphertext)
        let plaintext = try await crypto.decrypt(ciphertext: cipher, from: env.senderMailboxID)
        let stored = StoredMessage(
            msgID: env.msgID,
            conversationID: env.senderMailboxID,
            isOutgoing: false,
            plaintext: plaintext,
            state: .delivered,
            inboxSeq: env.inboxSeq
        )
        // 若本地落盘抛出错误，此行直接中断，绝不执行下方 ackAndDestroy。
        let inserted = try await store.saveIncomingIfAbsent(stored, advanceSeqTo: env.inboxSeq)
        try await transport.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: env.msgID)
        return inserted
    }

    /// 断线重连后从 `lastAckedSeq` 顺序补拉全部未签收消息。
    public func syncMissingMessages(pageSize: Int = 50) async throws -> Int {
        var cursor = try await store.lastAckedSeq()
        var newlyInserted = 0
        while true {
            let batch = try await transport.pullSince(afterSeq: cursor, limit: pageSize)
            if batch.isEmpty { break }
            for env in batch {
                if try await handleIncoming(env) {
                    newlyInserted += 1
                }
                if env.inboxSeq > cursor {
                    cursor = env.inboxSeq
                }
            }
            if batch.count < pageSize { break }
        }
        return newlyInserted
    }
}

/// 10 MiB 分片上传规划器。
public struct MultipartUploadPlan: Sendable, Equatable {
    public let kind: MediaKind
    public let totalBytes: Int64
    public let chunkSize: Int64
    public let partCount: Int

    public init(kind: MediaKind, totalBytes: Int64, chunkSize: Int64 = EasyChatLimits.chunkSizeBytes) throws {
        self.partCount = try validateMediaQuota(kind: kind, sizeBytes: totalBytes, chunkSize: chunkSize)
        self.kind = kind
        self.totalBytes = totalBytes
        self.chunkSize = chunkSize
    }
}
