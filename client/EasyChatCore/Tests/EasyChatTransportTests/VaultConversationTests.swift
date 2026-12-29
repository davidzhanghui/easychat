import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import XCTest

/// 会话与联系人解耦：删除聊天保留联系人、新消息自动恢复会话、删除联系人、备份兼容。
final class VaultConversationTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots.removeAll()
        super.tearDown()
    }

    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-conv-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        return root
    }

    private func contact(_ id: String, _ name: String, unread: Int = 0) -> ContactRecord {
        ContactRecord(
            mailboxID: id,
            displayName: name,
            ed25519PublicKey: Data(repeating: 7, count: 32),
            keyAgreementPublicKey: Data(repeating: 8, count: 32),
            deliveryToken: "dt-\(id)-1234567890",
            unreadCount: unread
        )
    }

    private func text(_ msgID: String, _ conv: String, _ body: String = "hi") -> ChatMessage {
        ChatMessage(msgID: msgID, conversationID: conv, isOutgoing: false, content: .text(body), state: .delivered)
    }

    /// 写入：A 会话一条文本 + 一张图片；B 会话一条文本。返回 A 的附件相对路径。
    private func seed(_ vault: EncryptedVaultStore) async throws -> String {
        try await vault.upsertContact(contact("peer-a", "林夏", unread: 3))
        try await vault.upsertContact(contact("peer-b", "周默"))
        let path = try await vault.writeEncryptedAttachment(blobID: "conv-img", data: Data("IMG".utf8))
        try await vault.appendChatMessage(text("a-1", "peer-a"))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "a-2",
            conversationID: "peer-a",
            isOutgoing: true,
            content: .image(AttachmentRecord(
                blobID: "conv-img", kind: .image, fileName: "a.jpg", mimeType: "image/jpeg",
                sizeBytes: 3, localRelativePath: path
            )),
            state: .delivered
        ))
        try await vault.appendChatMessage(text("b-1", "peer-b"))
        return path
    }

    // Given A 有文本与图片，When 删除与 A 的聊天，Then 记录与附件物理删除、联系人保留且会话隐藏、其他会话不受影响。
    func testDeleteConversationKeepsContactAndPhysicallyRemovesAttachments() async throws {
        let root = makeRoot()
        let key = InMemoryMasterKeyProvider()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let path = try await seed(vault)
        let fileURL = root.appendingPathComponent("attachments/\(path)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let freed = try await vault.deleteConversation(mailboxID: "peer-a")
        XCTAssertEqual(freed, 3 + Int64("hi".utf8.count))

        let aMessages = await vault.chatMessages(conversationID: "peer-a")
        let bMessages = await vault.chatMessages(conversationID: "peer-b")
        XCTAssertTrue(aMessages.isEmpty)
        XCTAssertEqual(bMessages.map(\.msgID), ["b-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let contacts = await vault.listContacts()
        XCTAssertEqual(Set(contacts.map(\.mailboxID)), ["peer-a", "peer-b"])
        XCTAssertEqual(contacts.first { $0.mailboxID == "peer-a" }?.unreadCount, 0)

        let hidden = await vault.hiddenConversationIDs()
        XCTAssertEqual(hidden, ["peer-a"])

        // 隐藏状态持久化
        let reopened = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let hiddenAfterReopen = await reopened.hiddenConversationIDs()
        XCTAssertEqual(hiddenAfterReopen, ["peer-a"])
    }

    // Given 已删除与 A 的聊天，When 收到/发出新消息或主动打开会话，Then 会话自动恢复可见。
    func testNewMessageOrExplicitOpenUnhidesConversation() async throws {
        let vault = try EncryptedVaultStore(baseDirectory: makeRoot(), masterKeyProvider: InMemoryMasterKeyProvider())
        _ = try await seed(vault)

        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        try await vault.appendChatMessage(text("a-3", "peer-a", "again"), incrementUnread: true)
        var hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)
        let unread = await vault.contact(mailboxID: "peer-a")?.unreadCount
        XCTAssertEqual(unread, 1)

        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        try await vault.commitSignalState(Data([1]), replacing: nil, incoming: text("a-4", "peer-a"))
        hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)

        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        let stored = StoredMessage(msgID: "a-5", conversationID: "peer-a", isOutgoing: false,
                                   plaintext: Data("x".utf8), state: .delivered, inboxSeq: 9, createdAt: Date())
        _ = try await vault.saveIncomingIfAbsent(stored, advanceSeqTo: 9)
        hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)

        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        try await vault.unhideConversation(mailboxID: "peer-a")
        hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)
        let messages = await vault.chatMessages(conversationID: "peer-a")
        XCTAssertTrue(messages.isEmpty, "主动打开已删除的会话应为空白会话")
    }

    // Given A 与 B，When 删除联系人 A，Then A 的联系人、记录、附件与隐藏标记全部移除，B 不受影响。
    func testDeleteContactRemovesContactMessagesAndAttachments() async throws {
        let root = makeRoot()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        let path = try await seed(vault)
        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        try await vault.appendChatMessage(text("a-9", "peer-a"))
        _ = try await vault.deleteConversation(mailboxID: "peer-a")

        _ = try await vault.deleteContact(mailboxID: "peer-a")

        let contacts = await vault.listContacts()
        XCTAssertEqual(contacts.map(\.mailboxID), ["peer-b"])
        let aMessages = await vault.chatMessages(conversationID: "peer-a")
        XCTAssertTrue(aMessages.isEmpty)
        let bMessages = await vault.chatMessages(conversationID: "peer-b")
        XCTAssertEqual(bMessages.count, 1)
        let hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(path)").path))

        // 删除不存在的联系人为无操作
        let freed = try await vault.deleteContact(mailboxID: "not-exist")
        XCTAssertEqual(freed, 0)
    }

    // 删除聊天不得越界删除附件目录外的文件（伪造的穿越路径会被忽略）。
    func testDeleteConversationIgnoresTraversalAttachmentPaths() async throws {
        let root = makeRoot()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        try await vault.upsertContact(contact("peer-a", "林夏"))
        let outside = root.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: outside)
        try await vault.appendChatMessage(ChatMessage(
            msgID: "evil",
            conversationID: "peer-a",
            isOutgoing: false,
            content: .document(AttachmentRecord(
                blobID: "x", kind: .document, fileName: "x", mimeType: "text/plain",
                sizeBytes: 4, localRelativePath: "../outside.txt"
            )),
            state: .delivered
        ))
        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    // 备份携带隐藏会话（schema v3），并兼容导入旧版 v2 备份。
    func testBackupCarriesHiddenConversationsAndAcceptsLegacyV2() async throws {
        let source = try EncryptedVaultStore(baseDirectory: makeRoot(), masterKeyProvider: InMemoryMasterKeyProvider())
        try await source.saveIdentity(IdentityKeyGenerator.generateIdentity(displayName: "me"), signalState: Data([1]))
        try await source.upsertContact(contact("peer-a", "林夏"))
        try await source.upsertContact(contact("peer-b", "周默"))
        try await source.appendChatMessage(text("b-1", "peer-b"))
        _ = try await source.deleteConversation(mailboxID: "peer-a")

        let exported = await source.exportBackupPayload()
        let payload = try XCTUnwrap(exported)
        XCTAssertEqual(payload.schemaVersion, 3)
        XCTAssertEqual(payload.hiddenConversationIDs, ["peer-a"])

        let sealed = try EncryptedBackupArchive.seal(payload, passphrase: "pw")
        let opened = try EncryptedBackupArchive.open(sealed, passphrase: "pw")
        let target = try EncryptedVaultStore(baseDirectory: makeRoot(), masterKeyProvider: InMemoryMasterKeyProvider())
        try await target.importBackupPayload(opened)
        let restoredHidden = await target.hiddenConversationIDs()
        XCTAssertEqual(restoredHidden, ["peer-a"])

        let legacy = BackupArchivePayload(
            schemaVersion: 2,
            identity: payload.identity,
            contacts: payload.contacts,
            messages: payload.messages,
            lastAckedSeq: 0,
            signalStateData: Data([1])
        )
        let legacySealed = try EncryptedBackupArchive.seal(legacy, passphrase: "pw")
        try await target.importBackupPayload(EncryptedBackupArchive.open(legacySealed, passphrase: "pw"))
        let legacyHidden = await target.hiddenConversationIDs()
        XCTAssertTrue(legacyHidden.isEmpty)
    }

    // 旧版 vault.enc（不含 hiddenConversationIDs 字段）可正常打开且所有会话默认可见。
    func testLegacyVaultIndexWithoutHiddenConversationIDsOpensCleanly() async throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keyProvider = InMemoryMasterKeyProvider()
        let rawKey = try keyProvider.loadOrCreateMasterKey()
        let symKey = SymmetricKey(data: rawKey)

        struct LegacySnapshot: Codable {
            var identity: LocalIdentitySecrets?
            var contacts: [ContactRecord]
            var messages: [ChatMessage]
            var lastAckedSeq: Int64
            var relayServerURL: String
        }
        let legacy = LegacySnapshot(
            identity: nil,
            contacts: [contact("peer-legacy", "老用户")],
            messages: [text("old-1", "peer-legacy", "历史消息")],
            lastAckedSeq: 42,
            relayServerURL: "http://127.0.0.1:8080"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(legacy)
        let sealed = try AES.GCM.seal(plaintext, using: symKey, authenticating: Data("easychat-vault-index-v1".utf8))
        try XCTUnwrap(sealed.combined).write(to: root.appendingPathComponent("vault.enc"))

        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: keyProvider)
        let hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)
        let contacts = await vault.listContacts()
        XCTAssertEqual(contacts.map(\.mailboxID), ["peer-legacy"])
        let messages = await vault.chatMessages(conversationID: "peer-legacy")
        XCTAssertEqual(messages.map(\.msgID), ["old-1"])
        let seq = try await vault.lastAckedSeq()
        XCTAssertEqual(seq, 42)
    }

    // 删除联系人时原子更新 Signal 状态，拒绝过时快照。
    func testDeleteContactAtomicallyUpdatesSignalStateAndRejectsStaleSnapshot() async throws {
        let root = makeRoot()
        let key = InMemoryMasterKeyProvider()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let path = try await seed(vault)
        let initialState = Data("signal-v1".utf8)
        let updatedState = Data("signal-v2".utf8)
        try await vault.saveSignalStateData(initialState)

        do {
            _ = try await vault.deleteContact(
                mailboxID: "peer-a",
                updatedSignalState: updatedState,
                replacing: Data("stale".utf8)
            )
            XCTFail("stale signal state must be rejected")
        } catch VaultError.staleSignalState {}

        // 拒绝后联系人、消息、附件与 Signal 状态均保持原样
        let stillHasA = await vault.contact(mailboxID: "peer-a")
        XCTAssertNotNil(stillHasA)
        let stillMsgs = await vault.chatMessages(conversationID: "peer-a")
        XCTAssertEqual(stillMsgs.count, 2)
        let stillState = await vault.loadSignalStateData()
        XCTAssertEqual(stillState, initialState)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(path)").path))

        // 匹配快照时原子删除联系人、消息、附件并更新 Signal 状态
        _ = try await vault.deleteContact(
            mailboxID: "peer-a",
            updatedSignalState: updatedState,
            replacing: initialState
        )
        let removedA = await vault.contact(mailboxID: "peer-a")
        XCTAssertNil(removedA)
        let finalState = await vault.loadSignalStateData()
        XCTAssertEqual(finalState, updatedState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(path)").path))

        let reopened = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let persistedState = await reopened.loadSignalStateData()
        let persistedContacts = await reopened.listContacts()
        XCTAssertEqual(persistedState, updatedState)
        XCTAssertEqual(persistedContacts.map(\.mailboxID), ["peer-b"])
    }

    // purgeLocalData 不得越界删除附件目录外的文件，deleteUnreferencedAttachment 仅删未引用文件。
    func testPurgeLocalDataIgnoresTraversalPath() async throws {
        let root = makeRoot()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        try await vault.upsertContact(contact("peer-a", "林夏"))
        let outside = root.appendingPathComponent("outside-purge.txt")
        try Data("keep".utf8).write(to: outside)
        try await vault.appendChatMessage(ChatMessage(
            msgID: "evil-purge",
            conversationID: "peer-a",
            isOutgoing: false,
            content: .document(AttachmentRecord(
                blobID: "x", kind: .document, fileName: "x", mimeType: "text/plain",
                sizeBytes: 4, localRelativePath: "../outside-purge.txt"
            )),
            state: .delivered
        ))
        _ = try await vault.purgeLocalData(conversationIDs: ["peer-a"], category: .document)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))

        // deleteUnreferencedAttachment：引用中的文件不删，未引用的单层文件才删，穿越路径忽略
        let refRel = try await vault.writeEncryptedAttachment(blobID: "ref-keep", data: Data("keep".utf8))
        let orphanRel = try await vault.writeEncryptedAttachment(blobID: "orphan", data: Data("drop".utf8))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "keep-msg",
            conversationID: "peer-a",
            isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "ref-keep", kind: .image, fileName: "k.jpg", mimeType: "image/jpeg",
                sizeBytes: 4, localRelativePath: refRel
            )),
            state: .delivered
        ))
        await vault.deleteUnreferencedAttachment(relativePath: "../outside-purge.txt")
        await vault.deleteUnreferencedAttachment(relativePath: refRel)
        await vault.deleteUnreferencedAttachment(relativePath: orphanRel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(refRel)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(orphanRel)").path))
    }

    // localRelativePath == "." 不得删除整个附件目录；共享同一附件文件时删其一不误删物理文件。
    func testDeleteConversationIgnoresDotPathAndPreservesSharedAttachment() async throws {
        let root = makeRoot()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        try await vault.upsertContact(contact("peer-a", "林夏"))
        try await vault.upsertContact(contact("peer-b", "周默"))
        let sharedRel = try await vault.writeEncryptedAttachment(blobID: "shared-blob", data: Data("SHARED".utf8))
        let otherRel = try await vault.writeEncryptedAttachment(blobID: "other-blob", data: Data("OTHER".utf8))

        // peer-a 包含伪造 "." 路径与共享附件
        try await vault.appendChatMessage(ChatMessage(
            msgID: "dot-msg", conversationID: "peer-a", isOutgoing: false,
            content: .document(AttachmentRecord(
                blobID: "dot", kind: .document, fileName: "dot", mimeType: "application/octet-stream",
                sizeBytes: 1, localRelativePath: "."
            )), state: .delivered
        ))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "shared-a", conversationID: "peer-a", isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "shared-blob", kind: .image, fileName: "s.jpg", mimeType: "image/jpeg",
                sizeBytes: 6, localRelativePath: sharedRel
            )), state: .delivered
        ))
        // peer-b 同时引用 sharedRel 与自己的 otherRel
        try await vault.appendChatMessage(ChatMessage(
            msgID: "shared-b", conversationID: "peer-b", isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "shared-blob", kind: .image, fileName: "s.jpg", mimeType: "image/jpeg",
                sizeBytes: 6, localRelativePath: sharedRel
            )), state: .delivered
        ))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "other-b", conversationID: "peer-b", isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "other-blob", kind: .image, fileName: "o.jpg", mimeType: "image/jpeg",
                sizeBytes: 5, localRelativePath: otherRel
            )), state: .delivered
        ))

        _ = try await vault.deleteConversation(mailboxID: "peer-a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(sharedRel)").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(otherRel)").path))

        _ = try await vault.deleteConversation(mailboxID: "peer-b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(sharedRel)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(otherRel)").path))
    }

    // 删除联系人写入已删除集合，重新添加后清除；requireExistingContact 消除并发 TOCTOU。
    func testDeleteContactMarksDeletedAndCommitSignalStateRejectsMissingContact() async throws {
        let vault = try EncryptedVaultStore(baseDirectory: makeRoot(), masterKeyProvider: InMemoryMasterKeyProvider())
        try await vault.upsertContact(contact("peer-a", "林夏"))
        try await vault.saveSignalStateData(Data([1]))

        _ = try await vault.deleteContact(mailboxID: "peer-a", updatedSignalState: Data([2]), replacing: Data([1]))
        let isDeleted = await vault.isDeletedContact("peer-a")
        XCTAssertTrue(isDeleted)

        do {
            try await vault.commitSignalState(
                Data([3]),
                replacing: Data([2]),
                incoming: text("late-msg", "peer-a", "late"),
                incrementUnread: true,
                requireExistingContact: true
            )
            XCTFail("expected contactNotFound")
        } catch VaultError.contactNotFound {}

        let state = await vault.loadSignalStateData()
        XCTAssertEqual(state, Data([2]))
        let hasMsg = await vault.hasMessage(msgID: "late-msg")
        XCTAssertFalse(hasMsg)

        // 重新配对添加后清除已删除标记
        try await vault.upsertContact(contact("peer-a", "林夏"))
        let isDeletedAfterReAdd = await vault.isDeletedContact("peer-a")
        XCTAssertFalse(isDeletedAfterReAdd)
    }

    // 对不存在的联系人执行 deleteConversation 必须为无操作且不污染 hiddenConversationIDs。
    func testDeleteConversationForUnknownMailboxIsNoOp() async throws {
        let vault = try EncryptedVaultStore(baseDirectory: makeRoot(), masterKeyProvider: InMemoryMasterKeyProvider())
        let freed = try await vault.deleteConversation(mailboxID: "ghost-peer")
        XCTAssertEqual(freed, 0)
        let hidden = await vault.hiddenConversationIDs()
        XCTAssertTrue(hidden.isEmpty)
    }
}
