import CryptoKit
import EasyChatDomain
import Foundation

public enum VaultError: Error, Sendable, Equatable {
    case decryptionFailed
    case invalidPath
    case attachmentNotFound
}

private struct VaultIndexSnapshot: Codable, Sendable {
    var identity: LocalIdentitySecrets?
    var contacts: [ContactRecord]
    var messages: [ChatMessage]
    var lastAckedSeq: Int64
    var relayServerURL: String
    var pinnedCertSHA256: String?
    var ratchetSnapshotsData: Data?
}

/// 本地零明文加密仓库：
/// - 身份私钥、联系人、聊天记录、游标与附件二进制全部采用 `AES-256-GCM` + Keychain 主密钥加密存储。
/// - 磁盘上绝不出现明文聊天内容或明文媒体文件。
/// - 支持按联系人/类型统计占用、单会话清理、批量永久删除及 `.ecbk` 备份导出/导入。
public actor EncryptedVaultStore: LocalMessageStore {
    private let baseDirectory: URL
    private let attachmentsDirectory: URL
    private let indexFileURL: URL
    private let masterKeyProvider: MasterKeyProvider
    private var cachedMasterKey: SymmetricKey?
    private var snapshot: VaultIndexSnapshot

    public init(
        baseDirectory: URL,
        masterKeyProvider: MasterKeyProvider = KeychainMasterKeyProvider(),
        defaultServerURL: String = "http://127.0.0.1:8080"
    ) throws {
        self.baseDirectory = baseDirectory
        self.attachmentsDirectory = baseDirectory.appendingPathComponent("attachments", isDirectory: true)
        self.indexFileURL = baseDirectory.appendingPathComponent("vault.enc", isDirectory: false)
        self.masterKeyProvider = masterKeyProvider
        self.snapshot = VaultIndexSnapshot(
            identity: nil,
            contacts: [],
            messages: [],
            lastAckedSeq: 0,
            relayServerURL: defaultServerURL,
            pinnedCertSHA256: nil,
            ratchetSnapshotsData: nil
        )

        let fm = FileManager.default
        try fm.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)

        let rawKey = try masterKeyProvider.loadOrCreateMasterKey()
        let symKey = SymmetricKey(data: rawKey)
        self.cachedMasterKey = symKey

        if fm.fileExists(atPath: indexFileURL.path) {
            let cipher = try Data(contentsOf: indexFileURL)
            let plaintext = try Self.decrypt(cipher, key: symKey, aad: "easychat-vault-index-v1")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            self.snapshot = try decoder.decode(VaultIndexSnapshot.self, from: plaintext)
        }
    }

    public static func defaultVaultURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return appSupport
            .appendingPathComponent("EasyChat", isDirectory: true)
            .appendingPathComponent("LocalVault", isDirectory: true)
    }

    public func vaultPathDisplay() -> String {
        let path = baseDirectory.path
        if let home = ProcessInfo.processInfo.environment["HOME"], path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - 身份与节点设置

    public func loadIdentity() -> LocalIdentitySecrets? {
        snapshot.identity
    }

    public func saveIdentity(_ secrets: LocalIdentitySecrets) throws {
        snapshot.identity = secrets
        try persistIndex()
    }

    public func loadRelayServerURL() -> String {
        snapshot.relayServerURL
    }

    public func saveRelayServerURL(_ url: String) throws {
        snapshot.relayServerURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        try persistIndex()
    }

    public func loadPinnedCertSHA256() -> String {
        snapshot.pinnedCertSHA256 ?? ""
    }

    public func savePinnedCertSHA256(_ pin: String) throws {
        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.pinnedCertSHA256 = trimmed.isEmpty ? nil : trimmed
        try persistIndex()
    }

    public func saveRatchetSnapshotsData(_ data: Data) throws {
        snapshot.ratchetSnapshotsData = data
        try persistIndex()
    }

    public func loadRatchetSnapshotsData() -> Data? {
        snapshot.ratchetSnapshotsData
    }

    // MARK: - 联系人管理

    public func listContacts() -> [ContactRecord] {
        snapshot.contacts.sorted { a, b in
            let la = lastMessage(in: a.mailboxID)?.createdAt ?? a.addedAt
            let lb = lastMessage(in: b.mailboxID)?.createdAt ?? b.addedAt
            return la > lb
        }
    }

    public func contact(mailboxID: String) -> ContactRecord? {
        snapshot.contacts.first { $0.mailboxID == mailboxID }
    }

    public func upsertContact(_ contact: ContactRecord) throws {
        if let idx = snapshot.contacts.firstIndex(where: { $0.mailboxID == contact.mailboxID }) {
            snapshot.contacts[idx] = contact
        } else {
            snapshot.contacts.append(contact)
        }
        try persistIndex()
    }

    public func markConversationRead(_ mailboxID: String) throws {
        guard let idx = snapshot.contacts.firstIndex(where: { $0.mailboxID == mailboxID }) else { return }
        let old = snapshot.contacts[idx]
        guard old.unreadCount != 0 else { return }
        snapshot.contacts[idx] = ContactRecord(
            mailboxID: old.mailboxID,
            displayName: old.displayName,
            ed25519PublicKey: old.ed25519PublicKey,
            keyAgreementPublicKey: old.keyAgreementPublicKey,
            deliveryToken: old.deliveryToken,
            unreadCount: 0,
            addedAt: old.addedAt
        )
        try persistIndex()
    }

    // MARK: - 聊天消息

    public func chatMessages(conversationID: String) -> [ChatMessage] {
        snapshot.messages
            .filter { $0.conversationID == conversationID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func hasMessage(msgID: String) -> Bool {
        snapshot.messages.contains { $0.msgID == msgID }
    }

    public func lastMessage(in conversationID: String) -> ChatMessage? {
        snapshot.messages
            .filter { $0.conversationID == conversationID }
            .max { $0.createdAt < $1.createdAt }
    }

    public func appendChatMessage(_ message: ChatMessage, incrementUnread: Bool = false) throws {
        if !snapshot.messages.contains(where: { $0.msgID == message.msgID }) {
            snapshot.messages.append(message)
        }
        if incrementUnread, let idx = snapshot.contacts.firstIndex(where: { $0.mailboxID == message.conversationID }) {
            let old = snapshot.contacts[idx]
            snapshot.contacts[idx] = ContactRecord(
                mailboxID: old.mailboxID,
                displayName: old.displayName,
                ed25519PublicKey: old.ed25519PublicKey,
                keyAgreementPublicKey: old.keyAgreementPublicKey,
                deliveryToken: old.deliveryToken,
                unreadCount: old.unreadCount + 1,
                addedAt: old.addedAt
            )
        }
        try persistIndex()
    }

    public func updateChatMessageState(msgID: String, state: MessageDeliveryState) throws {
        guard let idx = snapshot.messages.firstIndex(where: { $0.msgID == msgID }) else { return }
        snapshot.messages[idx].state = state
        try persistIndex()
    }

    // MARK: - 加密附件读写

    public func writeEncryptedAttachment(blobID: String, data plaintext: Data) throws -> String {
        let safeName = blobID.replacingOccurrences(of: "/", with: "_")
        guard !safeName.isEmpty, !safeName.contains("..") else {
            throw VaultError.invalidPath
        }
        let rel = "\(safeName).ecblob"
        let url = attachmentsDirectory.appendingPathComponent(rel)
        let key = try requireKey()
        let cipher = try Self.encrypt(plaintext, key: key, aad: "easychat-blob|\(rel)")
        try cipher.write(to: url, options: .atomic)
        return rel
    }

    public func readEncryptedAttachment(relativePath: String) throws -> Data {
        guard !relativePath.isEmpty, !relativePath.contains(".."), !relativePath.contains("/") else {
            throw VaultError.invalidPath
        }
        let url = attachmentsDirectory.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VaultError.attachmentNotFound
        }
        let cipher = try Data(contentsOf: url)
        let key = try requireKey()
        return try Self.decrypt(cipher, key: key, aad: "easychat-blob|\(relativePath)")
    }

    // MARK: - 本机存储统计与批量永久删除

    public func storageStats() -> LocalVaultStats {
        let fm = FileManager.default
        var usages: [ConversationStorageUsage] = []
        var total: Int64 = 0

        for contact in snapshot.contacts {
            var img: Int64 = 0
            var vid: Int64 = 0
            var aud: Int64 = 0
            var doc: Int64 = 0
            var msgBytes: Int64 = 0

            for msg in snapshot.messages where msg.conversationID == contact.mailboxID {
                switch msg.content {
                case .text(let s):
                    msgBytes += Int64(s.utf8.count)
                case .image(let r):
                    img += r.sizeBytes
                case .video(let r):
                    vid += r.sizeBytes
                case .voice(let r):
                    aud += r.sizeBytes
                case .document(let r):
                    doc += r.sizeBytes
                }
            }
            let usage = ConversationStorageUsage(
                id: contact.mailboxID,
                displayName: contact.displayName,
                imageBytes: img,
                videoBytes: vid,
                audioBytes: aud,
                documentBytes: doc,
                messageBytes: msgBytes
            )
            total += usage.bytes(for: .all)
            usages.append(usage)
        }

        // 若索引文件本身有大小，将其保底计入展示
        if let attrs = try? fm.attributesOfItem(atPath: indexFileURL.path),
           let fileSize = attrs[.size] as? Int64 {
            total = max(total, fileSize)
        }

        return LocalVaultStats(
            totalBytes: total,
            conversationCount: snapshot.contacts.count,
            messageCount: snapshot.messages.count,
            vaultPathDisplay: vaultPathDisplay(),
            usages: usages.sorted { $0.bytes(for: .all) > $1.bytes(for: .all) }
        )
    }

    public func purgeLocalData(conversationIDs: Set<String>, category: StorageCategory) throws -> Int64 {
        let fm = FileManager.default
        var removedBytes: Int64 = 0
        var kept: [ChatMessage] = []
        kept.reserveCapacity(snapshot.messages.count)

        for msg in snapshot.messages {
            guard conversationIDs.contains(msg.conversationID) else {
                kept.append(msg)
                continue
            }
            let shouldRemove: Bool
            if category == .all {
                shouldRemove = true
            } else {
                shouldRemove = (msg.content.storageCategory == category)
            }

            if shouldRemove {
                if let att = msg.content.attachment {
                    removedBytes += att.sizeBytes
                    let url = attachmentsDirectory.appendingPathComponent(att.localRelativePath)
                    try? fm.removeItem(at: url)
                } else if case .text(let s) = msg.content {
                    removedBytes += Int64(s.utf8.count)
                }
            } else {
                kept.append(msg)
            }
        }
        snapshot.messages = kept
        try persistIndex()
        return removedBytes
    }

    // MARK: - 备份导出与导入

    public func exportBackupPayload() -> BackupArchivePayload? {
        guard let identity = snapshot.identity else { return nil }
        var blobs: [String: String] = [:]
        for msg in snapshot.messages {
            if let att = msg.content.attachment,
               let data = try? readEncryptedAttachment(relativePath: att.localRelativePath) {
                blobs[att.localRelativePath] = data.base64EncodedString()
            }
        }
        return BackupArchivePayload(
            identity: identity,
            contacts: snapshot.contacts,
            messages: snapshot.messages,
            lastAckedSeq: snapshot.lastAckedSeq,
            attachmentDataBase64: blobs
        )
    }

    public func importBackupPayload(_ payload: BackupArchivePayload) throws {
        snapshot.identity = payload.identity
        snapshot.contacts = payload.contacts
        snapshot.messages = payload.messages
        snapshot.lastAckedSeq = payload.lastAckedSeq

        for (relPath, b64) in payload.attachmentDataBase64 {
            if let data = Data(base64Encoded: b64) {
                let key = try requireKey()
                let url = attachmentsDirectory.appendingPathComponent(relPath)
                let cipher = try Self.encrypt(data, key: key, aad: "easychat-blob|\(relPath)")
                try cipher.write(to: url, options: .atomic)
            }
        }
        try persistIndex()
    }

    // MARK: - LocalMessageStore 协议实现

    public func saveOutgoing(_ message: StoredMessage) async throws {
        let text = String(data: message.plaintext, encoding: .utf8) ?? ""
        let chat = ChatMessage(
            msgID: message.msgID,
            conversationID: message.conversationID,
            isOutgoing: true,
            content: .text(text),
            state: message.state,
            inboxSeq: message.inboxSeq,
            createdAt: message.createdAt
        )
        try appendChatMessage(chat)
    }

    public func updateState(msgID: String, state: MessageDeliveryState) async throws {
        try updateChatMessageState(msgID: msgID, state: state)
    }

    public func pendingOutgoing() async throws -> [StoredMessage] {
        snapshot.messages
            .filter { $0.isOutgoing && ($0.state == .pending || $0.state == .sending || $0.state == .failed) }
            .map {
                StoredMessage(
                    msgID: $0.msgID,
                    conversationID: $0.conversationID,
                    isOutgoing: true,
                    plaintext: Data($0.content.previewText.utf8),
                    state: $0.state,
                    inboxSeq: $0.inboxSeq,
                    createdAt: $0.createdAt
                )
            }
    }

    public func saveIncomingIfAbsent(_ message: StoredMessage, advanceSeqTo seq: Int64) async throws -> Bool {
        if snapshot.messages.contains(where: { $0.msgID == message.msgID }) {
            if seq > snapshot.lastAckedSeq {
                snapshot.lastAckedSeq = seq
                try persistIndex()
            }
            return false
        }
        let content: MessageContent
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(MessageContent.self, from: message.plaintext) {
            content = decoded
        } else {
            content = .text(String(data: message.plaintext, encoding: .utf8) ?? "")
        }
        let chat = ChatMessage(
            msgID: message.msgID,
            conversationID: message.conversationID,
            isOutgoing: false,
            content: content,
            state: .delivered,
            inboxSeq: seq,
            createdAt: message.createdAt
        )
        snapshot.messages.append(chat)
        if seq > snapshot.lastAckedSeq {
            snapshot.lastAckedSeq = seq
        }
        try persistIndex()
        return true
    }

    public func lastAckedSeq() async throws -> Int64 {
        snapshot.lastAckedSeq
    }

    public func allMessages(conversationID: String) async throws -> [StoredMessage] {
        chatMessages(conversationID: conversationID).map {
            StoredMessage(
                msgID: $0.msgID,
                conversationID: $0.conversationID,
                isOutgoing: $0.isOutgoing,
                plaintext: Data($0.content.previewText.utf8),
                state: $0.state,
                inboxSeq: $0.inboxSeq,
                createdAt: $0.createdAt
            )
        }
    }

    // MARK: - 内部加解密

    private func requireKey() throws -> SymmetricKey {
        if let cachedMasterKey { return cachedMasterKey }
        let raw = try masterKeyProvider.loadOrCreateMasterKey()
        let key = SymmetricKey(data: raw)
        cachedMasterKey = key
        return key
    }

    private func persistIndex() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(snapshot)
        let key = try requireKey()
        let cipher = try Self.encrypt(plaintext, key: key, aad: "easychat-vault-index-v1")
        try cipher.write(to: indexFileURL, options: .atomic)
    }

    private static func encrypt(_ data: Data, key: SymmetricKey, aad: String) throws -> Data {
        let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(aad.utf8))
        guard let combined = sealed.combined else {
            throw VaultError.decryptionFailed
        }
        return combined
    }

    private static func decrypt(_ combined: Data, key: SymmetricKey, aad: String) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: Data(aad.utf8))
        } catch {
            throw VaultError.decryptionFailed
        }
    }
}
