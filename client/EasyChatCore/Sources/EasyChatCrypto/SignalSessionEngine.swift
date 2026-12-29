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
    case persistenceCorrupted
}

/// Signal Protocol 会话引擎抽象层。
/// 在挂载 `LibSignalClient` + 三端 `LibSignalFfi.xcframework`（`v0.110.0`）时，
/// `LibSignalSessionAdapter` 直接调用官方 Rust 实现的 PQXDH (Kyber1024) + Double Ratchet，
/// 并支持完整状态序列化、跨重启持久化与失败回滚。
public protocol SignalSessionEngine: Sendable {
    func establishSession(with bundle: SignalPreKeyBundle) async throws
    func encrypt(plaintext: Data, for peerMailboxID: String) async throws -> SignalCiphertext
    func decrypt(ciphertext: SignalCiphertext, from peerMailboxID: String) async throws -> Data
}

#if canImport(LibSignalClient)
private struct SignalAddressKey: Codable, Hashable, Sendable {
    let name: String
    let deviceID: UInt32

    init(_ addr: ProtocolAddress) {
        self.name = addr.name
        self.deviceID = addr.deviceId
    }

    func toAddress() throws -> ProtocolAddress {
        try ProtocolAddress(name: name, deviceId: deviceID)
    }
}

private struct SignalIdentityEntry: Codable, Sendable {
    let address: SignalAddressKey
    let publicKey: Data
}

private struct SignalSessionEntry: Codable, Sendable {
    let address: SignalAddressKey
    let record: Data
}

private struct SignalBaseKeyEntry: Codable, Sendable {
    let combinedID: UInt64
    let baseKeys: [Data]
}

private struct SignalStoreSnapshot: Codable, Sendable {
    let schemaVersion: Int
    let localMailboxID: String?
    let identityKeyPair: Data
    let registrationID: UInt32
    let publicKeys: [SignalIdentityEntry]
    let preKeys: [UInt32: Data]
    let signedPreKeys: [UInt32: Data]
    let kyberPreKeys: [UInt32: Data]
    let kyberPreKeysUsed: [UInt32]
    let baseKeysSeen: [SignalBaseKeyEntry]
    let sessions: [SignalSessionEntry]
    let nextPreKeyID: UInt32
    let nextSignedPreKeyID: UInt32
    let nextKyberPreKeyID: UInt32
}

private final class PersistentLibSignalStore: IdentityKeyStore, PreKeyStore, SignedPreKeyStore, KyberPreKeyStore, SessionStore {
    private var publicKeys: [ProtocolAddress: IdentityKey] = [:]
    private var privateKey: IdentityKeyPair
    private var registrationId: UInt32
    private var prekeyMap: [UInt32: PreKeyRecord] = [:]
    private var signedPrekeyMap: [UInt32: SignedPreKeyRecord] = [:]
    private var kyberPrekeyMap: [UInt32: KyberPreKeyRecord] = [:]
    private var kyberPrekeysUsed: Set<UInt32> = []
    private var baseKeysSeen: [UInt64: [PublicKey]] = [:]
    private var sessionMap: [ProtocolAddress: SessionRecord] = [:]

    init() {
        self.privateKey = IdentityKeyPair.generate()
        self.registrationId = UInt32.random(in: 1...0x3FFF)
    }

    init(snapshot: SignalStoreSnapshot) throws {
        self.privateKey = try IdentityKeyPair(bytes: snapshot.identityKeyPair)
        self.registrationId = snapshot.registrationID
        for entry in snapshot.publicKeys {
            self.publicKeys[try entry.address.toAddress()] = try IdentityKey(bytes: entry.publicKey)
        }
        for (id, bytes) in snapshot.preKeys {
            self.prekeyMap[id] = try PreKeyRecord(bytes: bytes)
        }
        for (id, bytes) in snapshot.signedPreKeys {
            self.signedPrekeyMap[id] = try SignedPreKeyRecord(bytes: bytes)
        }
        for (id, bytes) in snapshot.kyberPreKeys {
            self.kyberPrekeyMap[id] = try KyberPreKeyRecord(bytes: bytes)
        }
        self.kyberPrekeysUsed = Set(snapshot.kyberPreKeysUsed)
        for entry in snapshot.baseKeysSeen {
            self.baseKeysSeen[entry.combinedID] = try entry.baseKeys.map { try PublicKey($0) }
        }
        for entry in snapshot.sessions {
            self.sessionMap[try entry.address.toAddress()] = try SessionRecord(bytes: entry.record)
        }
    }

    func exportSnapshot(localMailboxID: String, nextPreKeyID: UInt32, nextSignedPreKeyID: UInt32, nextKyberPreKeyID: UInt32) -> SignalStoreSnapshot {
        SignalStoreSnapshot(
            schemaVersion: 2,
            localMailboxID: localMailboxID,
            identityKeyPair: privateKey.serialize(),
            registrationID: registrationId,
            publicKeys: publicKeys.map { SignalIdentityEntry(address: SignalAddressKey($0.key), publicKey: $0.value.serialize()) },
            preKeys: prekeyMap.mapValues { $0.serialize() },
            signedPreKeys: signedPrekeyMap.mapValues { $0.serialize() },
            kyberPreKeys: kyberPrekeyMap.mapValues { $0.serialize() },
            kyberPreKeysUsed: Array(kyberPrekeysUsed),
            baseKeysSeen: baseKeysSeen.map { SignalBaseKeyEntry(combinedID: $0.key, baseKeys: $0.value.map { $0.serialize() }) },
            sessions: sessionMap.map { SignalSessionEntry(address: SignalAddressKey($0.key), record: $0.value.serialize()) },
            nextPreKeyID: nextPreKeyID,
            nextSignedPreKeyID: nextSignedPreKeyID,
            nextKyberPreKeyID: nextKyberPreKeyID
        )
    }

    func hasUsableSession(for address: ProtocolAddress) -> Bool {
        guard let session = sessionMap[address] else { return false }
        return session.hasCurrentState
    }

    func deleteSession(for address: ProtocolAddress) {
        sessionMap.removeValue(forKey: address)
        publicKeys.removeValue(forKey: address)
    }

    func identityKeyPair(context: StoreContext) throws -> IdentityKeyPair {
        privateKey
    }

    func localRegistrationId(context: StoreContext) throws -> UInt32 {
        registrationId
    }

    func saveIdentity(_ identity: IdentityKey, for address: ProtocolAddress, context: StoreContext) throws -> IdentityChange {
        let old = publicKeys.updateValue(identity, forKey: address)
        return (old == nil || old == identity) ? .newOrUnchanged : .replacedExisting
    }

    func isTrustedIdentity(_ identity: IdentityKey, for address: ProtocolAddress, direction: Direction, context: StoreContext) throws -> Bool {
        if let pk = publicKeys[address] {
            return pk == identity
        }
        return true
    }

    func identity(for address: ProtocolAddress, context: StoreContext) throws -> IdentityKey? {
        publicKeys[address]
    }

    func loadPreKey(id: UInt32, context: StoreContext) throws -> PreKeyRecord {
        guard let record = prekeyMap[id] else {
            throw SignalError.invalidKeyIdentifier("no prekey with this identifier")
        }
        return record
    }

    func storePreKey(_ record: PreKeyRecord, id: UInt32, context: StoreContext) throws {
        prekeyMap[id] = record
    }

    func removePreKey(id: UInt32, context: StoreContext) throws {
        prekeyMap.removeValue(forKey: id)
    }

    func loadSignedPreKey(id: UInt32, context: StoreContext) throws -> SignedPreKeyRecord {
        guard let record = signedPrekeyMap[id] else {
            throw SignalError.invalidKeyIdentifier("no signed prekey with this identifier")
        }
        return record
    }

    func storeSignedPreKey(_ record: SignedPreKeyRecord, id: UInt32, context: StoreContext) throws {
        signedPrekeyMap[id] = record
    }

    func loadKyberPreKey(id: UInt32, context: StoreContext) throws -> KyberPreKeyRecord {
        guard let record = kyberPrekeyMap[id] else {
            throw SignalError.invalidKeyIdentifier("no kyber prekey with this identifier")
        }
        return record
    }

    func storeKyberPreKey(_ record: KyberPreKeyRecord, id: UInt32, context: StoreContext) throws {
        kyberPrekeyMap[id] = record
    }

    func markKyberPreKeyUsed(id: UInt32, signedPreKeyId: UInt32, baseKey: PublicKey, context: StoreContext) throws {
        let bothKeyIds = (UInt64(id) << 32) | UInt64(signedPreKeyId)
        if baseKeysSeen[bothKeyIds, default: []].contains(baseKey) {
            throw SignalError.invalidMessage("reused base key")
        }
        baseKeysSeen[bothKeyIds, default: []].append(baseKey)
        kyberPrekeysUsed.insert(id)
    }

    func loadSession(for address: ProtocolAddress, context: StoreContext) throws -> SessionRecord? {
        sessionMap[address]
    }

    func loadExistingSessions(for addresses: [ProtocolAddress], context: StoreContext) throws -> [SessionRecord] {
        try addresses.map { address in
            guard let session = sessionMap[address] else {
                throw SignalError.sessionNotFound("\(address)")
            }
            return session
        }
    }

    func storeSession(_ record: SessionRecord, for address: ProtocolAddress, context: StoreContext) throws {
        sessionMap[address] = record
    }
}
#endif

/// 官方 `signalapp/libsignal` `v0.110.0` Swift FFI 适配器（支持 iOS 与 macOS，内置状态持久化与回滚）。
public actor LibSignalSessionAdapter: SignalSessionEngine {
    #if canImport(LibSignalClient)
    public static let isOfficialLibSignalLinked = true

    private let localMailboxID: String
    private let localAddress: ProtocolAddress
    private var store: PersistentLibSignalStore
    private let context = NullContext()
    private var nextPreKeyID: UInt32 = 1
    private var nextSignedPreKeyID: UInt32 = 1
    private var nextKyberPreKeyID: UInt32 = 1

    private static func isValidSnapshot(_ snap: SignalStoreSnapshot, for localMailboxID: String) -> Bool {
        switch snap.schemaVersion {
        case 2:
            return snap.localMailboxID == localMailboxID
        case 1:
            if let existing = snap.localMailboxID {
                return existing == localMailboxID
            }
            return true
        default:
            return false
        }
    }

    public init(localMailboxID: String, persistedState: Data? = nil) throws {
        self.localMailboxID = localMailboxID
        self.localAddress = try ProtocolAddress(name: localMailboxID, deviceId: 1)
        if let persistedState, !persistedState.isEmpty {
            let snap = try JSONDecoder().decode(SignalStoreSnapshot.self, from: persistedState)
            guard Self.isValidSnapshot(snap, for: localMailboxID) else { throw SignalEngineError.persistenceCorrupted }
            self.store = try PersistentLibSignalStore(snapshot: snap)
            self.nextPreKeyID = max(1, snap.nextPreKeyID)
            self.nextSignedPreKeyID = max(1, snap.nextSignedPreKeyID)
            self.nextKyberPreKeyID = max(1, snap.nextKyberPreKeyID)
        } else {
            self.store = PersistentLibSignalStore()
        }
    }

    public func exportState() throws -> Data {
        let snap = store.exportSnapshot(
            localMailboxID: localMailboxID,
            nextPreKeyID: nextPreKeyID,
            nextSignedPreKeyID: nextSignedPreKeyID,
            nextKyberPreKeyID: nextKyberPreKeyID
        )
        return try JSONEncoder().encode(snap)
    }

    public func restoreState(_ data: Data) throws {
        guard let snap = try? JSONDecoder().decode(SignalStoreSnapshot.self, from: data),
              Self.isValidSnapshot(snap, for: localMailboxID) else {
            throw SignalEngineError.persistenceCorrupted
        }
        self.store = try PersistentLibSignalStore(snapshot: snap)
        self.nextPreKeyID = max(1, snap.nextPreKeyID)
        self.nextSignedPreKeyID = max(1, snap.nextSignedPreKeyID)
        self.nextKyberPreKeyID = max(1, snap.nextKyberPreKeyID)
    }

    public func hasSession(for peerMailboxID: String) -> Bool {
        guard let addr = try? ProtocolAddress(name: peerMailboxID, deviceId: 1) else {
            return false
        }
        return store.hasUsableSession(for: addr)
    }

    /// 移除指定联系人的 Signal 会话与已保存身份公钥（删除联系人时调用，便于日后重新配对建链）。
    public func deleteSession(for peerMailboxID: String) {
        guard let addr = try? ProtocolAddress(name: peerMailboxID, deviceId: 1) else {
            return
        }
        store.deleteSession(for: addr)
    }

    /// 生成可上传的真实 Signal PQXDH 预密钥包（含 Kyber1024 后量子预密钥及可选一批 One-Time PreKeys）。
    public func generatePublishedBundle(oneTimeKeyCount: Int = 1) throws -> (bundle: SignalPreKeyBundle, oneTimePreKeys: [(id: Int64, publicKey: Data)]) {
        let identityPair = try store.identityKeyPair(context: context)
        let registrationID = try store.localRegistrationId(context: context)
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)

        let spkID = nextSignedPreKeyID
        nextSignedPreKeyID += 1
        let spkPriv = PrivateKey.generate()
        let spkSig = identityPair.privateKey.generateSignature(message: spkPriv.publicKey.serialize())
        let spkRecord = try SignedPreKeyRecord(id: spkID, timestamp: timestamp, privateKey: spkPriv, signature: spkSig)
        try store.storeSignedPreKey(spkRecord, id: spkID, context: context)

        var otpks: [(id: Int64, publicKey: Data)] = []
        let count = max(1, oneTimeKeyCount)
        for _ in 0..<count {
            let otpkID = nextPreKeyID
            nextPreKeyID += 1
            let otpkPriv = PrivateKey.generate()
            let otpkRecord = try PreKeyRecord(id: otpkID, privateKey: otpkPriv)
            try store.storePreKey(otpkRecord, id: otpkID, context: context)
            otpks.append((id: Int64(otpkID), publicKey: otpkPriv.publicKey.serialize()))
        }

        let kyberID = nextKyberPreKeyID
        nextKyberPreKeyID += 1
        let kyberPair = KEMKeyPair.generate()
        let kyberSig = identityPair.privateKey.generateSignature(message: kyberPair.publicKey.serialize())
        let kyberRecord = try KyberPreKeyRecord(id: kyberID, timestamp: timestamp, keyPair: kyberPair, signature: kyberSig)
        try store.storeKyberPreKey(kyberRecord, id: kyberID, context: context)

        let bundle = SignalPreKeyBundle(
            mailboxID: localMailboxID,
            registrationID: registrationID,
            identityPublicKey: identityPair.identityKey.serialize(),
            signedPreKeyID: Int64(spkID),
            signedPreKey: spkPriv.publicKey.serialize(),
            signedPreKeySignature: spkSig,
            oneTimePreKeyID: otpks.first?.id,
            oneTimePreKey: otpks.first?.publicKey,
            kyberPreKeyID: kyberID,
            kyberPreKey: kyberPair.publicKey.serialize(),
            kyberPreKeySignature: kyberSig
        )
        return (bundle, otpks)
    }

    /// 兼容原有单包生成签名。
    public func generatePublishedBundle() throws -> SignalPreKeyBundle {
        try generatePublishedBundle(oneTimeKeyCount: 1).bundle
    }

    public func establishSession(with bundle: SignalPreKeyBundle) async throws {
        guard let kyberID = bundle.kyberPreKeyID,
              let kyberBytes = bundle.kyberPreKey,
              let kyberSig = bundle.kyberPreKeySignature,
              !kyberBytes.isEmpty,
              !kyberSig.isEmpty else {
            throw SignalEngineError.invalidPreKeyBundle
        }
        let remoteAddr = try ProtocolAddress(name: bundle.mailboxID, deviceId: 1)
        let identityKey = try IdentityKey(bytes: bundle.identityPublicKey)
        let signedPreKey = try PublicKey(bundle.signedPreKey)
        let kyberKey = try KEMPublicKey(kyberBytes)

        let signalBundle: PreKeyBundle
        if let otpkID = bundle.oneTimePreKeyID, let otpkBytes = bundle.oneTimePreKey, !otpkBytes.isEmpty {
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

    public init(localMailboxID: String = "", persistedState: Data? = nil) {}

    public func exportState() throws -> Data {
        throw SignalEngineError.libSignalUnavailable
    }

    public func restoreState(_ data: Data) throws {
        throw SignalEngineError.libSignalUnavailable
    }

    public func hasSession(for peerMailboxID: String) -> Bool {
        false
    }

    public func deleteSession(for peerMailboxID: String) {}

    public func generatePublishedBundle(oneTimeKeyCount: Int = 1) throws -> (bundle: SignalPreKeyBundle, oneTimePreKeys: [(id: Int64, publicKey: Data)]) {
        throw SignalEngineError.libSignalUnavailable
    }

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

    public func deleteSession(for peerMailboxID: String) {
        sharedKeys.removeValue(forKey: peerMailboxID)
        sendCounters.removeValue(forKey: peerMailboxID)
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
