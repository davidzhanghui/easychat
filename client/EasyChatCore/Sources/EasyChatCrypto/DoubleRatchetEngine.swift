import CryptoKit
import EasyChatDomain
import Foundation

/// 可持久化的前向安全双棘轮会话快照（存于本地加密库，不离开设备）。
public struct RatchetSessionSnapshot: Sendable, Codable, Equatable {
    public let peerMailboxID: String
    public var sendChainKey: Data
    public var recvChainKey: Data
    public var sendCounter: UInt64
    public var recvCounter: UInt64
    public var skippedMessageKeys: [String: Data]

    public init(
        peerMailboxID: String,
        sendChainKey: Data,
        recvChainKey: Data,
        sendCounter: UInt64 = 0,
        recvCounter: UInt64 = 0,
        skippedMessageKeys: [String: Data] = [:]
    ) {
        self.peerMailboxID = peerMailboxID
        self.sendChainKey = sendChainKey
        self.recvChainKey = recvChainKey
        self.sendCounter = sendCounter
        self.recvCounter = recvCounter
        self.skippedMessageKeys = skippedMessageKeys
    }
}

/// 基于 X25519 DH + HKDF-SHA256 对称链式棘轮 + AES-256-GCM 的轻量测试兜底引擎。
/// ⚠️ 仅限未链接 `LibSignalClient` 的纯 Swift 单元测试验证，缺少 DH 棘轮与泄露自愈，
/// **严禁用于生产通信**；正式客户端 `AppStore` 必须使用官方 `LibSignalSessionAdapter`。
public actor DoubleRatchetSessionEngine: SignalSessionEngine {
    private static let maxSkippedMessages = 64

    private var sessions: [String: RatchetSessionSnapshot] = [:]

    public init(initialSnapshots: [RatchetSessionSnapshot] = []) {
        for snap in initialSnapshots {
            sessions[snap.peerMailboxID] = snap
        }
    }

    public func exportSnapshots() -> [RatchetSessionSnapshot] {
        Array(sessions.values)
    }

    public func hasSession(for peerMailboxID: String) -> Bool {
        sessions[peerMailboxID] != nil
    }

    public func restoreSnapshots(_ snapshots: [RatchetSessionSnapshot]) {
        for snap in snapshots {
            sessions[snap.peerMailboxID] = snap
        }
    }

    public func installSession(
        peerMailboxID: String,
        localMailboxID: String,
        localKeyAgreementPrivateKey: Data,
        remoteKeyAgreementPublicKey: Data
    ) throws {
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: localKeyAgreementPrivateKey)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteKeyAgreementPublicKey)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)

        let pairOrder = [localMailboxID, peerMailboxID].sorted()
        let salt = Data("easychat-dr-v1|\(pairOrder[0])|\(pairOrder[1])".utf8)
        let sendInfo = Data("send|\(localMailboxID)->\(peerMailboxID)".utf8)
        let recvInfo = Data("send|\(peerMailboxID)->\(localMailboxID)".utf8)

        let sendKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: sendInfo,
            outputByteCount: 32
        )
        let recvKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: recvInfo,
            outputByteCount: 32
        )

        sessions[peerMailboxID] = RatchetSessionSnapshot(
            peerMailboxID: peerMailboxID,
            sendChainKey: sendKey.withUnsafeBytes { Data($0) },
            recvChainKey: recvKey.withUnsafeBytes { Data($0) }
        )
    }

    public func establishSession(with bundle: SignalPreKeyBundle) async throws {
        // 使用预密钥包建立确定性初始根密钥（完整握手推荐调用 installSession 注入本地 X25519 私钥）。
        let seed = SHA256.hash(data: bundle.identityPublicKey + bundle.signedPreKey)
        let keyData = Data(seed)
        sessions[bundle.mailboxID] = RatchetSessionSnapshot(
            peerMailboxID: bundle.mailboxID,
            sendChainKey: keyData,
            recvChainKey: keyData
        )
    }

    public func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext {
        guard var session = sessions[peerMailboxID] else {
            throw SignalEngineError.sessionNotEstablished(peerMailboxID: peerMailboxID)
        }
        let counter = session.sendCounter
        let (nextChainKey, messageKey) = advanceChainKey(session.sendChainKey)
        session.sendChainKey = nextChainKey
        session.sendCounter = counter + 1
        sessions[peerMailboxID] = session

        let key = SymmetricKey(data: messageKey)
        let aad = Data("easychat-dr-msg-v1|\(counter)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw SignalEngineError.decryptionFailed
        }

        var body = Data()
        var beCounter = counter.bigEndian
        withUnsafeBytes(of: &beCounter) { body.append(contentsOf: $0) }
        body.append(combined)
        return SignalCiphertext(type: counter == 0 ? .preKeySignal : .signal, body: body)
    }

    public func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data {
        guard var session = sessions[peerMailboxID] else {
            throw SignalEngineError.sessionNotEstablished(peerMailboxID: peerMailboxID)
        }
        guard ciphertext.body.count > 8 else {
            throw SignalEngineError.decryptionFailed
        }

        let counter = readUInt64BE(ciphertext.body.prefix(8))
        let combined = Data(ciphertext.body.dropFirst(8))
        let aad = Data("easychat-dr-msg-v1|\(counter)".utf8)
        let skippedKeyID = "\(counter)"

        let messageKeyData: Data
        if let skipped = session.skippedMessageKeys.removeValue(forKey: skippedKeyID) {
            messageKeyData = skipped
            sessions[peerMailboxID] = session
        } else if counter < session.recvCounter {
            // 已经消费过的历史序号：防止重放攻击。
            throw SignalEngineError.decryptionFailed
        } else {
            let skipCount = counter - session.recvCounter
            guard skipCount <= UInt64(Self.maxSkippedMessages) else {
                throw SignalEngineError.decryptionFailed
            }
            while session.recvCounter < counter {
                let (nextChain, skippedMsgKey) = advanceChainKey(session.recvChainKey)
                session.skippedMessageKeys["\(session.recvCounter)"] = skippedMsgKey
                session.recvChainKey = nextChain
                session.recvCounter += 1
            }
            let (nextChain, msgKey) = advanceChainKey(session.recvChainKey)
            session.recvChainKey = nextChain
            session.recvCounter += 1
            messageKeyData = msgKey
            sessions[peerMailboxID] = session
        }

        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: SymmetricKey(data: messageKeyData), authenticating: aad)
        } catch {
            throw SignalEngineError.decryptionFailed
        }
    }

    private func advanceChainKey(_ chainKey: Data) -> (nextChainKey: Data, messageKey: Data) {
        let key = SymmetricKey(data: chainKey)
        let msgMac = HMAC<SHA256>.authenticationCode(for: Data([0x01]), using: key)
        let nextMac = HMAC<SHA256>.authenticationCode(for: Data([0x02]), using: key)
        return (Data(nextMac), Data(msgMac))
    }

    private func readUInt64BE(_ data: Data) -> UInt64 {
        var result: UInt64 = 0
        for b in data {
            result = (result << 8) | UInt64(b)
        }
        return result
    }
}
