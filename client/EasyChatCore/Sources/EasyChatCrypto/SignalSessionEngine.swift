import CryptoKit
import EasyChatDomain
import Foundation

#if canImport(LibSignalClient)
import LibSignalClient
#endif

public struct SignalPreKeyBundle: Sendable, Codable, Equatable {
    public let mailboxID: String
    public let registrationID: UInt32
    public let identityPublicKey: Data
    public let signedPreKeyID: Int64
    public let signedPreKey: Data
    public let signedPreKeySignature: Data
    public let oneTimePreKeyID: Int64?
    public let oneTimePreKey: Data?
    public let kyberPreKeyID: UInt32?
    public let kyberPreKey: Data?
    public let kyberPreKeySignature: Data?

    public init(
        mailboxID: String,
        registrationID: UInt32 = 1,
        identityPublicKey: Data,
        signedPreKeyID: Int64,
        signedPreKey: Data,
        signedPreKeySignature: Data,
        oneTimePreKeyID: Int64? = nil,
        oneTimePreKey: Data? = nil,
        kyberPreKeyID: UInt32? = nil,
        kyberPreKey: Data? = nil,
        kyberPreKeySignature: Data? = nil
    ) {
        self.mailboxID = mailboxID
        self.registrationID = registrationID
        self.identityPublicKey = identityPublicKey
        self.signedPreKeyID = signedPreKeyID
        self.signedPreKey = signedPreKey
        self.signedPreKeySignature = signedPreKeySignature
        self.oneTimePreKeyID = oneTimePreKeyID
        self.oneTimePreKey = oneTimePreKey
        self.kyberPreKeyID = kyberPreKeyID
        self.kyberPreKey = kyberPreKey
        self.kyberPreKeySignature = kyberPreKeySignature
    }
}

public struct SignalCiphertext: Sendable, Equatable {
    public let type: CipherMessageType
    public let body: Data

    public init(type: CipherMessageType, body: Data) {
        self.type = type
        self.body = body
    }
}

public enum SignalEngineError: Error, Sendable, Equatable {
    case sessionNotEstablished(peerMailboxID: String)
    case decryptionFailed
    case invalidPreKeyBundle
    case libSignalUnavailable
}

/// Signal Protocol 会话引擎抽象层。
/// 在挂载 `LibSignalClient` + 三端 `LibSignalFfi.xcframework`（`v0.110.0`）时，
/// `LibSignalSessionAdapter` 直接调用官方 Rust 实现的 PQXDH (Kyber1024) + Double Ratchet。
public protocol SignalSessionEngine: Sendable {
    func establishSession(with bundle: SignalPreKeyBundle) async throws
    func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext
    func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data
}

/// 官方 `signalapp/libsignal` `v0.110.0` Swift FFI 适配器（支持 iOS 与 macOS）。
public actor LibSignalSessionAdapter: SignalSessionEngine {
    #if canImport(LibSignalClient)
    public static let isOfficialLibSignalLinked = true

    private let localMailboxID: String
    private let localAddress: ProtocolAddress
    private let store: InMemorySignalProtocolStore
    private let context = NullContext()
    private var nextPreKeyID: UInt32 = 1
    private var nextSignedPreKeyID: UInt32 = 1
    private var nextKyberPreKeyID: UInt32 = 1

    public init(localMailboxID: String) throws {
        self.localMailboxID = localMailboxID
        self.localAddress = try ProtocolAddress(name: localMailboxID, deviceId: 1)
        self.store = InMemorySignalProtocolStore()
    }

    /// 生成可上传或通过连接码交换的真实 Signal PQXDH 预密钥包（含 Kyber1024 后量子预密钥）。
    public func generatePublishedBundle() throws -> SignalPreKeyBundle {
        let identityPair = try store.identityKeyPair(context: context)
        let registrationID = try store.localRegistrationId(context: context)
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)

        let spkID = nextSignedPreKeyID
        nextSignedPreKeyID += 1
        let spkPriv = PrivateKey.generate()
        let spkSig = identityPair.privateKey.generateSignature(message: spkPriv.publicKey.serialize())
        let spkRecord = try SignedPreKeyRecord(id: spkID, timestamp: timestamp, privateKey: spkPriv, signature: spkSig)
        try store.storeSignedPreKey(spkRecord, id: spkID, context: context)

        let otpkID = nextPreKeyID
        nextPreKeyID += 1
        let otpkPriv = PrivateKey.generate()
        let otpkRecord = try PreKeyRecord(id: otpkID, privateKey: otpkPriv)
        try store.storePreKey(otpkRecord, id: otpkID, context: context)

        let kyberID = nextKyberPreKeyID
        nextKyberPreKeyID += 1
        let kyberPair = KEMKeyPair.generate()
        let kyberSig = identityPair.privateKey.generateSignature(message: kyberPair.publicKey.serialize())
        let kyberRecord = try KyberPreKeyRecord(id: kyberID, timestamp: timestamp, keyPair: kyberPair, signature: kyberSig)
        try store.storeKyberPreKey(kyberRecord, id: kyberID, context: context)

        return SignalPreKeyBundle(
            mailboxID: localMailboxID,
            registrationID: registrationID,
            identityPublicKey: identityPair.identityKey.serialize(),
            signedPreKeyID: Int64(spkID),
            signedPreKey: spkPriv.publicKey.serialize(),
            signedPreKeySignature: spkSig,
            oneTimePreKeyID: Int64(otpkID),
            oneTimePreKey: otpkPriv.publicKey.serialize(),
            kyberPreKeyID: kyberID,
            kyberPreKey: kyberPair.publicKey.serialize(),
            kyberPreKeySignature: kyberSig
        )
    }

    public func establishSession(with bundle: SignalPreKeyBundle) async throws {
        guard let kyberID = bundle.kyberPreKeyID,
              let kyberBytes = bundle.kyberPreKey,
              let kyberSig = bundle.kyberPreKeySignature else {
            throw SignalEngineError.invalidPreKeyBundle
        }
        let remoteAddr = try ProtocolAddress(name: bundle.mailboxID, deviceId: 1)
        let identityKey = try IdentityKey(bytes: bundle.identityPublicKey)
        let signedPreKey = try PublicKey(bundle.signedPreKey)
        let kyberKey = try KEMPublicKey(kyberBytes)

        let signalBundle: PreKeyBundle
        if let otpkID = bundle.oneTimePreKeyID, let otpkBytes = bundle.oneTimePreKey {
            let otpk = try PublicKey(otpkBytes)
            signalBundle = try PreKeyBundle(
                registrationId: bundle.registrationID,
                deviceId: 1,
                prekeyId: UInt32(otpkID),
                prekey: otpk,
                signedPrekeyId: UInt32(bundle.signedPreKeyID),
                signedPrekey: signedPreKey,
                signedPrekeySignature: bundle.signedPreKeySignature,
                identity: identityKey,
                kyberPrekeyId: kyberID,
                kyberPrekey: kyberKey,
                kyberPrekeySignature: kyberSig
            )
        } else {
            signalBundle = try PreKeyBundle(
                registrationId: bundle.registrationID,
                deviceId: 1,
                signedPrekeyId: UInt32(bundle.signedPreKeyID),
                signedPrekey: signedPreKey,
                signedPrekeySignature: bundle.signedPreKeySignature,
                identity: identityKey,
                kyberPrekeyId: kyberID,
                kyberPrekey: kyberKey,
                kyberPrekeySignature: kyberSig
            )
        }

        try processPreKeyBundle(
            signalBundle,
            for: remoteAddr,
            ourAddress: localAddress,
            sessionStore: store,
            identityStore: store,
            context: context
        )
    }

    public func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext {
        let remoteAddr = try ProtocolAddress(name: peerMailboxID, deviceId: 1)
        let cipher = try signalEncrypt(
            message: plaintext,
            for: remoteAddr,
            localAddress: localAddress,
            sessionStore: store,
            identityStore: store,
            context: context
        )
        let mappedType: CipherMessageType = (cipher.messageType == .preKey) ? .preKeySignal : .signal
        return SignalCiphertext(type: mappedType, body: cipher.serialize())
    }

    public func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data {
        let remoteAddr = try ProtocolAddress(name: peerMailboxID, deviceId: 1)
        do {
            switch ciphertext.type {
            case .preKeySignal:
                let msg = try PreKeySignalMessage(bytes: ciphertext.body)
                return try signalDecryptPreKey(
                    message: msg,
                    from: remoteAddr,
                    localAddress: localAddress,
                    sessionStore: store,
                    identityStore: store,
                    preKeyStore: store,
                    signedPreKeyStore: store,
                    kyberPreKeyStore: store,
                    context: context
                )
            case .signal, .unspecified:
                let msg = try SignalMessage(bytes: ciphertext.body)
                return try signalDecrypt(
                    message: msg,
                    from: remoteAddr,
                    to: localAddress,
                    sessionStore: store,
                    identityStore: store,
                    context: context
                )
            case .pairHandshake:
                throw SignalEngineError.decryptionFailed
            }
        } catch {
            throw SignalEngineError.decryptionFailed
        }
    }
    #else
    public static let isOfficialLibSignalLinked = false

    public init(localMailboxID: String = "") {}

    public func generatePublishedBundle() throws -> SignalPreKeyBundle {
        throw SignalEngineError.libSignalUnavailable
    }

    public func establishSession(with bundle: SignalPreKeyBundle) async throws {
        throw SignalEngineError.libSignalUnavailable
    }

    public func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext {
        throw SignalEngineError.libSignalUnavailable
    }

    public func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data {
        throw SignalEngineError.libSignalUnavailable
    }
    #endif
}

/// 仅供自动化测试验证业务闭环与不丢消息契约的内存引擎（严禁用于生产加密通信）。
public actor ContractSignalSessionEngine: SignalSessionEngine {
    private var sharedKeys: [String: SymmetricKey] = [:]
    private var sendCounters: [String: UInt64] = [:]

    public init() {}

    public func installTestSharedKey(_ key: Data, for peerMailboxID: String) {
        sharedKeys[peerMailboxID] = SymmetricKey(data: key)
    }

    public func establishSession(with bundle: SignalPreKeyBundle) async throws {
        let derived = SHA256.hash(data: bundle.identityPublicKey)
        sharedKeys[bundle.mailboxID] = SymmetricKey(data: derived)
    }

    public func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext {
        guard let key = sharedKeys[peerMailboxID] else {
            throw SignalEngineError.sessionNotEstablished(peerMailboxID: peerMailboxID)
        }
        let seq = sendCounters[peerMailboxID] ?? 0
        sendCounters[peerMailboxID] = seq + 1

        let aad = Data("easychat-contract|\(peerMailboxID)|\(seq)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw SignalEngineError.decryptionFailed
        }
        var payload = Data()
        var beSeq = seq.bigEndian
        withUnsafeBytes(of: &beSeq) { payload.append(contentsOf: $0) }
        payload.append(combined)

        let type: CipherMessageType = (seq == 0) ? .preKeySignal : .signal
        return SignalCiphertext(type: type, body: payload)
    }

    public func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data {
        guard let key = sharedKeys[peerMailboxID] else {
            throw SignalEngineError.sessionNotEstablished(peerMailboxID: peerMailboxID)
        }
        guard ciphertext.body.count > 8 else {
            throw SignalEngineError.decryptionFailed
        }
        let seqBytes = Array(ciphertext.body.prefix(8))
        var seq: UInt64 = 0
        for byte in seqBytes {
            seq = (seq << 8) | UInt64(byte)
        }
        let combined = Data(ciphertext.body.dropFirst(8))
        let aad = Data("easychat-contract|\(peerMailboxID)|\(seq)".utf8)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw SignalEngineError.decryptionFailed
        }
    }
}
