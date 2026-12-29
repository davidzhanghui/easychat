import CryptoKit
import EasyChatDomain
import Foundation

public enum VaultError: Error, Sendable, Equatable {
    case decryptionFailed
    case operationsInProgress
    case staleSignalState
    case invalidPath
    case attachmentNotFound
    case contactNotFound
}

private struct VaultIndexSnapshot: Codable, Sendable {
    var identity: LocalIdentitySecrets?
    var contacts: [ContactRecord]
    var messages: [ChatMessage]
    var lastAckedSeq: Int64
    var relayServerURL: String
    var pinnedCertSHA256: String?
    var ratchetSnapshotsData: Data?
    var signalStateData: Data?
    var attachmentGeneration: UUID?
    /// 已从聊天列表删除、但联系人保留的会话（可选字段，兼容旧索引）。
    var hiddenConversationIDs: Set<String>?
    /// 已显式删除的联系人邮箱 ID（用于拒收其重发握手与及时 ACK 销毁残留密文）。
    var deletedContactMailboxIDs: Set<String>?
}

/// 本地零明文加密仓库：
/// - 身份私钥、联系人、聊天记录、游标与附件二进制全部采用 `AES-256-GCM` + Keychain 主密钥加密存储。
/// - 磁盘上绝不出现明文聊天内容或明文媒体文件。
/// - 支持按联系人/类型统计占用、单会话清理、批量永久删除及 `.ecbk` 备份导出/导入。
public actor EncryptedVaultStore: LocalMessageStore {
    private let baseDirectory: URL
    private var attachmentsDirectory: URL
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
            if let generation = self.snapshot.attachmentGeneration {
                self.attachmentsDirectory = baseDirectory.appendingPathComponent(generation.uuidString, isDirectory: true)
            }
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

    public func saveIdentity(_ secrets: LocalIdentitySecrets, signalState: Data? = nil) throws {
        let previous = snapshot
        snapshot.identity = secrets
        snapshot.signalStateData = signalState
        do { try persistIndex() } catch { snapshot = previous; throw error }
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

    public func saveSignalStateData(_ data: Data) throws {
        try commitSignalState(data, replacing: snapshot.signalStateData)
    }

    /// 只允许从当前版本提交。消息、未读数与会话状态一起原子写入同一份索引。
    public func commitSignalState(_ data: Data, replacing expected: Data?,
                                  incoming: ChatMessage? = nil, incrementUnread: Bool = false,
                                  requireExistingContact: Bool = false) throws {
        guard snapshot.signalStateData == expected else { throw VaultError.staleSignalState }
        let previous = snapshot
        snapshot.signalStateData = data
        do {
            if let incoming {
                if requireExistingContact {
                    guard snapshot.contacts.contains(where: { $0.mailboxID == incoming.conversationID }) else {
                        throw VaultError.contactNotFound
                    }
                }
                guard !hasMessage(msgID: incoming.msgID) else { throw VaultError.staleSignalState }
                try appendChatMessage(incoming, incrementUnread: incrementUnread)
            } else {
                try persistIndex()
            }
        } catch {
            snapshot = previous
            throw error
        }
    }

    public func loadSignalStateData() -> Data? {
        snapshot.signalStateData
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

    public func isDeletedContact(_ mailboxID: String) -> Bool {
        snapshot.deletedContactMailboxIDs?.contains(mailboxID) == true
    }

    public func upsertContact(_ contact: ContactRecord) throws {
        let previous = snapshot
        if let idx = snapshot.contacts.firstIndex(where: { $0.mailboxID == contact.mailboxID }) {
            snapshot.contacts[idx] = contact
        } else {
            snapshot.contacts.append(contact)
        }
        snapshot.deletedContactMailboxIDs?.remove(contact.mailboxID)
        do { try persistIndex() } catch { snapshot = previous; throw error }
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
        let previous = snapshot
        if !snapshot.messages.contains(where: { $0.msgID == message.msgID }) {
            snapshot.messages.append(message)
            // 新消息（收或发）使已删除的会话自动回到聊天列表
            snapshot.hiddenConversationIDs?.remove(message.conversationID)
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
        do { try persistIndex() } catch { snapshot = previous; throw error }
    }

    public func updateChatMessageState(msgID: String, state: MessageDeliveryState) throws {
        guard let idx = snapshot.messages.firstIndex(where: { $0.msgID == msgID }) else { return }
        snapshot.messages[idx].state = state
        try persistIndex()
    }

    // MARK: - 会话与联系人解耦（删除聊天 / 删除联系人）

    /// 已从聊天列表删除、联系人仍保留的会话 ID。
    public func hiddenConversationIDs() -> Set<String> {
        snapshot.hiddenConversationIDs ?? []
    }

    /// 删除聊天：物理删除该会话全部本地消息与加密附件、清零未读并从聊天列表隐藏；
    /// 保留联系人与 Signal 会话状态。索引先落盘成功后再删除文件，失败时内存状态回滚。
    @discardableResult
    public func deleteConversation(mailboxID: String) throws -> Int64 {
        guard snapshot.contacts.contains(where: { $0.mailboxID == mailboxID }) else { return 0 }
        let previous = snapshot
        let removed = removeMessagesFromSnapshot(conversationID: mailboxID)
        resetUnread(mailboxID)
        var hidden = snapshot.hiddenConversationIDs ?? []
        hidden.insert(mailboxID)
        snapshot.hiddenConversationIDs = hidden
        do { try persistIndex() } catch { snapshot = previous; throw error }
        removeAttachmentFiles(removed)
        return Self.byteCount(of: removed)
    }

    /// 主动打开已删除的会话（如从通讯录「发消息」）时恢复其在聊天列表中的可见性。
    public func unhideConversation(mailboxID: String) throws {
        guard snapshot.hiddenConversationIDs?.contains(mailboxID) == true else { return }
        let previous = snapshot
        snapshot.hiddenConversationIDs?.remove(mailboxID)
        do { try persistIndex() } catch { snapshot = previous; throw error }
    }

    /// 删除联系人：移除联系人、其全部本地消息与加密附件、隐藏标记并记入已删除集合。
    /// 若传入 `updatedSignalState`，则在同一个原子索引写入中校验 `replacing` 并更新 Signal 状态。
    @discardableResult
    public func deleteContact(
        mailboxID: String,
        updatedSignalState: Data? = nil,
        replacing expectedSignalState: Data? = nil
    ) throws -> Int64 {
        if updatedSignalState != nil {
            guard snapshot.signalStateData == expectedSignalState else {
                throw VaultError.staleSignalState
            }
        }
        guard snapshot.contacts.contains(where: { $0.mailboxID == mailboxID }) else { return 0 }
        let previous = snapshot
        let removed = removeMessagesFromSnapshot(conversationID: mailboxID)
        snapshot.contacts.removeAll { $0.mailboxID == mailboxID }
        snapshot.hiddenConversationIDs?.remove(mailboxID)
        var deleted = snapshot.deletedContactMailboxIDs ?? []
        deleted.insert(mailboxID)
        snapshot.deletedContactMailboxIDs = deleted
        if let updatedSignalState {
            snapshot.signalStateData = updatedSignalState
        }
        do { try persistIndex() } catch { snapshot = previous; throw error }
        removeAttachmentFiles(removed)
        return Self.byteCount(of: removed)
    }

    /// 清理未被当前任何消息引用的单个加密附件文件（拒绝路径穿越与子目录）。
    public func deleteUnreferencedAttachment(relativePath: String) {
        guard Self.isSafeAttachmentFileName(relativePath) else { return }
        let isReferenced = snapshot.messages.contains { $0.content.attachment?.localRelativePath == relativePath }
        guard !isReferenced else { return }
        let baseStd = attachmentsDirectory.standardizedFileURL
        let targetURL = attachmentsDirectory.appendingPathComponent(relativePath)
        guard targetURL.standardizedFileURL.deletingLastPathComponent() == baseStd else { return }
        try? FileManager.default.removeItem(at: targetURL)
    }

    private func removeMessagesFromSnapshot(conversationID: String) -> [ChatMessage] {
        var removed: [ChatMessage] = []
        snapshot.messages.removeAll { msg in
            guard msg.conversationID == conversationID else { return false }
            removed.append(msg)
            return true
        }
        return removed
    }

    private func resetUnread(_ mailboxID: String) {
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
    }

    /// 仅允许附件目录内的单层 `.ecblob` 文件名，拒绝 `.`、`..`、路径分隔符与空字节。
    private static func isSafeAttachmentFileName(_ rel: String) -> Bool {
        !rel.isEmpty
            && rel != "."
            && rel != ".."
            && rel.hasSuffix(".ecblob")
            && rel != ".ecblob"
            && !rel.contains("/")
            && !rel.contains("\\")
            && !rel.contains("\0")
            && !rel.contains("..")
            && (rel as NSString).lastPathComponent == rel
    }

    private func removeAttachmentFiles(_ messages: [ChatMessage]) {
        let fm = FileManager.default
        let stillReferenced = Set(snapshot.messages.compactMap { $0.content.attachment?.localRelativePath })
        let baseStd = attachmentsDirectory.standardizedFileURL
        for msg in messages {
            guard let att = msg.content.attachment else { continue }
            let rel = att.localRelativePath
            guard Self.isSafeAttachmentFileName(rel), !stillReferenced.contains(rel) else { continue }
            let targetURL = attachmentsDirectory.appendingPathComponent(rel)
            guard targetURL.standardizedFileURL.deletingLastPathComponent() == baseStd else { continue }
            try? fm.removeItem(at: targetURL)
        }
    }

    private static func byteCount(of messages: [ChatMessage]) -> Int64 {
        messages.reduce(into: Int64(0)) { total, msg in
            if let att = msg.content.attachment {
                total += att.sizeBytes
            } else if case .text(let s) = msg.content {
                total += Int64(s.utf8.count)
            }
        }
    }

    // MARK: - 加密附件读写（ECVB1 4 MiB 流式分块加密，向下兼容旧单块格式）

    private static let streamBlobMagic = Data("ECVB1".utf8)
    private static let streamBlobChunkSize = 4 * 1024 * 1024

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

    /// 流式加密本地文件到 Vault（4 MiB 分块 AES-256-GCM + 魔数 ECVB1），避免将 200 MiB 视频整包读入内存。
    public func writeEncryptedAttachment(blobID: String, fromFile sourceURL: URL) throws -> String {
        let safeName = blobID.replacingOccurrences(of: "/", with: "_")
        guard !safeName.isEmpty, !safeName.contains("..") else {
            throw VaultError.invalidPath
        }
        let rel = "\(safeName).ecblob"
        let finalURL = attachmentsDirectory.appendingPathComponent(rel)
        let tempURL = attachmentsDirectory.appendingPathComponent(".\(safeName).\(UUID().uuidString).tmp")
        let fm = FileManager.default
        let key = try requireKey()

        guard fm.createFile(atPath: tempURL.path, contents: nil) else {
            throw VaultError.decryptionFailed
        }
        do {
            let inHandle = try FileHandle(forReadingFrom: sourceURL)
            defer { try? inHandle.close() }
            let outHandle = try FileHandle(forWritingTo: tempURL)
            defer { try? outHandle.close() }

            try outHandle.write(contentsOf: Self.streamBlobMagic)
            var index = 0
            let first = try Self.readExact(from: inHandle, maxBytes: Self.streamBlobChunkSize)
            if first.isEmpty {
                let cipher = try Self.encrypt(Data(), key: key, aad: "easychat-blob-v2|\(rel)|0|1")
                try outHandle.write(contentsOf: Self.encodeChunkHeader(count: cipher.count, isFinal: true))
                try outHandle.write(contentsOf: cipher)
            } else {
                var buffered = first
                while true {
                    let next = try Self.readExact(from: inHandle, maxBytes: Self.streamBlobChunkSize)
                    let isFinal = next.isEmpty
                    let slice = buffered
                    let chunkIndex = index
                    try autoreleasepool {
                        let aad = "easychat-blob-v2|\(rel)|\(chunkIndex)|\(isFinal ? 1 : 0)"
                        let cipher = try Self.encrypt(slice, key: key, aad: aad)
                        try outHandle.write(contentsOf: Self.encodeChunkHeader(count: cipher.count, isFinal: isFinal))
                        try outHandle.write(contentsOf: cipher)
                    }
                    index += 1
                    if isFinal { break }
                    buffered = next
                }
            }
            if fm.fileExists(atPath: finalURL.path) {
                _ = try fm.replaceItemAt(finalURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: finalURL)
            }
            return rel
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    public func readEncryptedAttachment(relativePath: String) throws -> Data {
        guard Self.isSafeAttachmentFileName(relativePath) else {
            throw VaultError.invalidPath
        }
        let url = attachmentsDirectory.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VaultError.attachmentNotFound
        }
        let key = try requireKey()
        let inHandle = try FileHandle(forReadingFrom: url)
        let prefix = try Self.readExact(from: inHandle, maxBytes: Self.streamBlobMagic.count)
        try? inHandle.close()

        if prefix == Self.streamBlobMagic {
            var output = Data()
            let readHandle = try FileHandle(forReadingFrom: url)
            defer { try? readHandle.close() }
            try Self.decryptStreamBlob(from: readHandle, relativePath: relativePath, key: key) { plain in
                output.append(plain)
            }
            return output
        }

        let cipher = try Data(contentsOf: url)
        return try Self.decrypt(cipher, key: key, aad: "easychat-blob|\(relativePath)")
    }

    /// 流式解密本地加密附件至指定临时文件（兼容 ECVB1 与旧单块格式）。
    public func decryptAttachment(relativePath: String, toFile destinationURL: URL) throws {
        guard Self.isSafeAttachmentFileName(relativePath) else {
            throw VaultError.invalidPath
        }
        let url = attachmentsDirectory.appendingPathComponent(relativePath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw VaultError.attachmentNotFound
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw VaultError.decryptionFailed
        }
        let key = try requireKey()
        do {
            let probe = try FileHandle(forReadingFrom: url)
            let prefix = try Self.readExact(from: probe, maxBytes: Self.streamBlobMagic.count)
            try? probe.close()

            if prefix == Self.streamBlobMagic {
                let inHandle = try FileHandle(forReadingFrom: url)
                defer { try? inHandle.close() }
                let outHandle = try FileHandle(forWritingTo: destinationURL)
                defer { try? outHandle.close() }
                try Self.decryptStreamBlob(from: inHandle, relativePath: relativePath, key: key) { plain in
                    try outHandle.write(contentsOf: plain)
                }
            } else {
                let cipher = try Data(contentsOf: url)
                let plain = try Self.decrypt(cipher, key: key, aad: "easychat-blob|\(relativePath)")
                try plain.write(to: destinationURL, options: .atomic)
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    private static func decryptStreamBlob(
        from handle: FileHandle,
        relativePath: String,
        key: SymmetricKey,
        onPlaintext: (Data) throws -> Void
    ) throws {
        let magic = try readExact(from: handle, maxBytes: streamBlobMagic.count)
        guard magic == streamBlobMagic else {
            throw VaultError.decryptionFailed
        }
        var index = 0
        var sawFinal = false
        let maxCipherLen = streamBlobChunkSize + 28
        while true {
            let header = try readExact(from: handle, maxBytes: 5)
            if header.isEmpty { break }
            if sawFinal { throw VaultError.decryptionFailed }
            guard header.count == 5 else { throw VaultError.decryptionFailed }
            let i = header.startIndex
            let len = (Int(header[i]) << 24) | (Int(header[i + 1]) << 16) | (Int(header[i + 2]) << 8) | Int(header[i + 3])
            let isFinalByte = header[i + 4]
            guard (isFinalByte == 0 || isFinalByte == 1), len >= 28, len <= maxCipherLen else {
                throw VaultError.decryptionFailed
            }
            let cipher = try readExact(from: handle, maxBytes: len)
            guard cipher.count == len else { throw VaultError.decryptionFailed }
            let isFinal = (isFinalByte == 1)
            let aad = "easychat-blob-v2|\(relativePath)|\(index)|\(isFinal ? 1 : 0)"
            let plain = try decrypt(cipher, key: key, aad: aad)
            try onPlaintext(plain)
            if isFinal { sawFinal = true }
            index += 1
        }
        guard sawFinal else {
            throw VaultError.decryptionFailed
        }
    }

    private static func encodeChunkHeader(count: Int, isFinal: Bool) -> Data {
        var d = Data(capacity: 5)
        var be = UInt32(count).bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        d.append(isFinal ? 1 : 0)
        return d
    }

    private static func readExact(from handle: FileHandle, maxBytes: Int) throws -> Data {
        var out = Data()
        while out.count < maxBytes {
            guard let part = try handle.read(upToCount: maxBytes - out.count), !part.isEmpty else {
                break
            }
            out.append(part)
        }
        return out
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
        let previous = snapshot
        var removed: [ChatMessage] = []
        var kept: [ChatMessage] = []
        kept.reserveCapacity(snapshot.messages.count)

        for msg in snapshot.messages {
            guard conversationIDs.contains(msg.conversationID) else {
                kept.append(msg)
                continue
            }
            let shouldRemove = (category == .all) || (msg.content.storageCategory == category)
            if shouldRemove {
                removed.append(msg)
            } else {
                kept.append(msg)
            }
        }
        snapshot.messages = kept
        do { try persistIndex() } catch { snapshot = previous; throw error }
        removeAttachmentFiles(removed)
        return Self.byteCount(of: removed)
    }

    /// 删除单条本地消息及其关联的本机加密附件文件（不触及服务端，服务端本就零留存）。
    public func deleteMessage(msgID: String) throws -> Int64 {
        guard let idx = snapshot.messages.firstIndex(where: { $0.msgID == msgID }) else {
            return 0
        }
        let previous = snapshot
        let target = snapshot.messages.remove(at: idx)
        do { try persistIndex() } catch { snapshot = previous; throw error }
        removeAttachmentFiles([target])
        return Self.byteCount(of: [target])
    }

    /// 一键清理全部会话的本地媒体缓存（图片、视频、语音、文档），保留纯文本对话与联系人。
    public func purgeAllMediaCache() throws -> Int64 {
        let previous = snapshot
        var removed: [ChatMessage] = []
        var kept: [ChatMessage] = []
        kept.reserveCapacity(snapshot.messages.count)

        for msg in snapshot.messages {
            if msg.content.attachment != nil {
                removed.append(msg)
            } else {
                kept.append(msg)
            }
        }
        snapshot.messages = kept
        do { try persistIndex() } catch { snapshot = previous; throw error }
        removeAttachmentFiles(removed)
        return Self.byteCount(of: removed)
    }

    // MARK: - 备份导出与导入

    public func exportBackupPayload() -> BackupArchivePayload? {
        guard let identity = snapshot.identity else { return nil }
        var blobs: [String: String] = [:]
        for msg in snapshot.messages {
            if let att = msg.content.attachment {
                guard let data = try? readEncryptedAttachment(relativePath: att.localRelativePath) else { return nil }
                blobs[att.localRelativePath] = data.base64EncodedString()
            }
        }
        return BackupArchivePayload(
            identity: identity,
            contacts: snapshot.contacts,
            messages: snapshot.messages,
            lastAckedSeq: snapshot.lastAckedSeq,
            signalStateData: snapshot.signalStateData,
            attachmentDataBase64: blobs,
            hiddenConversationIDs: (snapshot.hiddenConversationIDs ?? []).sorted()
        )
    }

    public func importBackupPayload(_ payload: BackupArchivePayload) throws {
        guard BackupArchivePayload.supportedSchemaVersions.contains(payload.schemaVersion),
              let state = payload.signalStateData, !state.isEmpty else {
            throw VaultError.decryptionFailed
        }
        let referenced = Set(payload.messages.compactMap { $0.content.attachment?.localRelativePath })
        guard referenced == Set(payload.attachmentDataBase64.keys) else { throw VaultError.attachmentNotFound }
        let previous = snapshot
        let previousDirectory = attachmentsDirectory
        let generation = UUID()
        let staging = baseDirectory.appendingPathComponent(generation.uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            let key = try requireKey()
            for (relPath, b64) in payload.attachmentDataBase64 {
                guard Self.isSafeAttachmentFileName(relPath),
                      let data = Data(base64Encoded: b64) else { throw VaultError.invalidPath }
                let cipher = try Self.encrypt(data, key: key, aad: "easychat-blob|\(relPath)")
                try cipher.write(to: staging.appendingPathComponent(relPath), options: .atomic)
            }
            snapshot.identity = payload.identity
            snapshot.contacts = payload.contacts
            snapshot.messages = payload.messages
            snapshot.lastAckedSeq = payload.lastAckedSeq
            snapshot.signalStateData = state
            snapshot.ratchetSnapshotsData = nil
            snapshot.attachmentGeneration = generation
            snapshot.deletedContactMailboxIDs = nil
            let knownContacts = Set(payload.contacts.map(\.mailboxID))
            let hidden = Set(payload.hiddenConversationIDs ?? []).intersection(knownContacts)
            snapshot.hiddenConversationIDs = hidden.isEmpty ? nil : hidden
            try persistIndex()
        } catch {
            snapshot = previous
            try? fm.removeItem(at: staging)
            throw error
        }
        attachmentsDirectory = staging
        try? fm.removeItem(at: previousDirectory)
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
        snapshot.hiddenConversationIDs?.remove(message.conversationID)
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
