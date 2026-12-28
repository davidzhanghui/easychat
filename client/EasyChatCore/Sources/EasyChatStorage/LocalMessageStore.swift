import EasyChatDomain
import Foundation

public struct StoredMessage: Sendable, Codable, Equatable {
    public let msgID: String
    public let conversationID: String
    public let isOutgoing: Bool
    public let plaintext: Data
    public var state: MessageDeliveryState
    public let inboxSeq: Int64
    public let createdAt: Date

    public init(
        msgID: String,
        conversationID: String,
        isOutgoing: Bool,
        plaintext: Data,
        state: MessageDeliveryState,
        inboxSeq: Int64 = 0,
        createdAt: Date = Date()
    ) {
        self.msgID = msgID
        self.conversationID = conversationID
        self.isOutgoing = isOutgoing
        self.plaintext = plaintext
        self.state = state
        self.inboxSeq = inboxSeq
        self.createdAt = createdAt
    }
}

public enum LocalStoreError: Error, Sendable, Equatable {
    case writeFailed
}

/// 本地加密数据库抽象（生产实现为 SQLCipher + Keychain 主密钥）。
public protocol LocalMessageStore: Sendable {
    func saveOutgoing(_ message: StoredMessage) async throws
    func updateState(msgID: String, state: MessageDeliveryState) async throws
    func pendingOutgoing() async throws -> [StoredMessage]
    func saveIncomingIfAbsent(_ message: StoredMessage, advanceSeqTo seq: Int64) async throws -> Bool
    func lastAckedSeq() async throws -> Int64
    func allMessages(conversationID: String) async throws -> [StoredMessage]
}

/// 用于单元与集成测试的并发安全内存存储，支持模拟写盘失败验证「先落盘再 ACK」。
public actor InMemoryMessageStore: LocalMessageStore {
    private var messages: [String: StoredMessage] = [:]
    private var order: [String] = []
    private var ackedSeq: Int64 = 0
    private var failNextIncomingWrite: Bool = false

    public init() {}

    public func setFailNextIncomingWrite(_ shouldFail: Bool) {
        failNextIncomingWrite = shouldFail
    }

    public func saveOutgoing(_ message: StoredMessage) async throws {
        if messages[message.msgID] == nil {
            order.append(message.msgID)
        }
        messages[message.msgID] = message
    }

    public func updateState(msgID: String, state: MessageDeliveryState) async throws {
        guard var msg = messages[msgID] else { return }
        msg.state = state
        messages[msgID] = msg
    }

    public func pendingOutgoing() async throws -> [StoredMessage] {
        order.compactMap { id in
            guard let msg = messages[id], msg.isOutgoing else { return nil }
            return (msg.state == .pending || msg.state == .sending || msg.state == .failed) ? msg : nil
        }
    }

    public func saveIncomingIfAbsent(_ message: StoredMessage, advanceSeqTo seq: Int64) async throws -> Bool {
        if failNextIncomingWrite {
            failNextIncomingWrite = false
            throw LocalStoreError.writeFailed
        }
        if messages[message.msgID] != nil {
            if seq > ackedSeq {
                ackedSeq = seq
            }
            return false
        }
        messages[message.msgID] = message
        order.append(message.msgID)
        if seq > ackedSeq {
            ackedSeq = seq
        }
        return true
    }

    public func lastAckedSeq() async throws -> Int64 {
        ackedSeq
    }

    public func allMessages(conversationID: String) async throws -> [StoredMessage] {
        order.compactMap { id in
            guard let msg = messages[id], msg.conversationID == conversationID else { return nil }
            return msg
        }
    }
}
