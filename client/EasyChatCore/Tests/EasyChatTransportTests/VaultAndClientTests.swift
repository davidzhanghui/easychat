import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import XCTest

final class VaultAndClientTests: XCTestCase {
    func testEncryptedVaultStoresZeroPlaintextAndPurgesByCategory() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try EncryptedVaultStore(
            baseDirectory: tmpDir,
            masterKeyProvider: InMemoryMasterKeyProvider()
        )
        let secretText = "SUPER_SECRET_MESSAGE_SHOULD_NOT_EXIST_ON_DISK"
        let contact = ContactRecord(
            mailboxID: "peer-linxia",
            displayName: "林夏",
            ed25519PublicKey: Data(repeating: 1, count: 32),
            keyAgreementPublicKey: Data(repeating: 2, count: 32),
            deliveryToken: "dt-token-1234567890"
        )
        try await vault.upsertContact(contact)
        let blobRel = try await vault.writeEncryptedAttachment(blobID: "img-1", data: Data("RAW_IMAGE_BYTES".utf8))

        try await vault.appendChatMessage(ChatMessage(
            msgID: "m1",
            conversationID: "peer-linxia",
            isOutgoing: false,
            content: .text(secretText),
            state: .delivered
        ))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "m2",
            conversationID: "peer-linxia",
            isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "img-1",
                kind: .image,
                fileName: "coffee.jpg",
                mimeType: "image/jpeg",
                sizeBytes: 1024,
                localRelativePath: blobRel
            )),
            state: .delivered
        ))

        // 验证磁盘密文零明文泄露
        let indexBytes = try Data(contentsOf: tmpDir.appendingPathComponent("vault.enc"))
        XCTAssertNil(indexBytes.range(of: Data(secretText.utf8)))
        let blobBytes = try Data(contentsOf: tmpDir.appendingPathComponent("attachments/\(blobRel)"))
        XCTAssertNil(blobBytes.range(of: Data("RAW_IMAGE_BYTES".utf8)))

        // 统计与按类型清理（仅删图片，保留文本）
        let statsBefore = await vault.storageStats()
        XCTAssertEqual(statsBefore.messageCount, 2)
        let removed = try await vault.purgeLocalData(conversationIDs: ["peer-linxia"], category: .image)
        XCTAssertEqual(removed, 1024)
        let remaining = await vault.chatMessages(conversationID: "peer-linxia")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining[0].msgID, "m1")
    }
}

extension VaultAndClientTests {
    func testAtomicReceiveAndBackupReplacesSignalState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = InMemoryMasterKeyProvider()
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let id = IdentityKeyGenerator.generateIdentity(displayName: "A")
        try await vault.saveIdentity(id)
        let before = Data([1]), after = Data([2])
        try await vault.saveSignalStateData(before)
        let message = ChatMessage(msgID: "rx", conversationID: "peer", isOutgoing: false, content: .text("ok"), state: .delivered, inboxSeq: 5)
        try await vault.commitSignalState(after, replacing: before, incoming: message)
        do {
            try await vault.commitSignalState(before, replacing: before)
            XCTFail("stale writer must not overwrite committed state")
        } catch VaultError.staleSignalState {}
        let reopened = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let exists = await reopened.hasMessage(msgID: "rx")
        XCTAssertTrue(exists)
        let result = await reopened.exportBackupPayload()
        let backup = try XCTUnwrap(result)
        let bytes = try EncryptedBackupArchive.seal(backup, passphrase: "secret")
        let restored = try EncryptedVaultStore(baseDirectory: root.appendingPathComponent("restore"), masterKeyProvider: InMemoryMasterKeyProvider())
        try await restored.saveSignalStateData(Data([99]))
        try await restored.importBackupPayload(EncryptedBackupArchive.open(bytes, passphrase: "secret"))
        let saved = await restored.loadSignalStateData()
        XCTAssertEqual(saved, after)
    }
}

extension VaultAndClientTests {
    func testBackupRestoresRealConversationAndRejectsDifferentIdentity() async throws {
        #if canImport(LibSignalClient)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = IdentityKeyGenerator.generateIdentity(displayName: "receiver")
        let mailbox = id.identity.mailboxID
        let receiver = try LibSignalSessionAdapter(localMailboxID: mailbox)
        let sender = try LibSignalSessionAdapter(localMailboxID: "sender")
        try await sender.establishSession(with: receiver.generatePublishedBundle())
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        let initial = try await receiver.exportState()
        try await vault.saveIdentity(id, signalState: initial)
        let cipher = try await sender.encrypt(plaintext: Data("first".utf8), for: mailbox)
        _ = try await receiver.decrypt(ciphertext: cipher, from: "sender")
        let msg = ChatMessage(msgID: "m", conversationID: "sender", isOutgoing: false, content: .text("first"), state: .delivered, inboxSeq: 1)
        try await vault.commitSignalState(receiver.exportState(), replacing: initial, incoming: msg)
        let result = await vault.exportBackupPayload()
        let archive = try EncryptedBackupArchive.seal(XCTUnwrap(result), passphrase: "test")
        let payload = try EncryptedBackupArchive.open(archive, passphrase: "test")
        let snapshot = try XCTUnwrap(payload.signalStateData)
        XCTAssertThrowsError(try LibSignalSessionAdapter(localMailboxID: "other", persistedState: snapshot))
        let restored = try LibSignalSessionAdapter(localMailboxID: mailbox, persistedState: snapshot)
        let reply = try await restored.encrypt(plaintext: Data("reply".utf8), for: "sender")
        let decoded = try await sender.decrypt(ciphertext: reply, from: mailbox)
        XCTAssertEqual(decoded, Data("reply".utf8))
        #else
        throw XCTSkip("libsignal unavailable")
        #endif
    }

    func testIndexWriteFailureLeavesMessageAndSignalUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        try FileManager.default.createDirectory(at: root.appendingPathComponent("vault.enc"), withIntermediateDirectories: true)
        let msg = ChatMessage(msgID: "failed", conversationID: "peer", isOutgoing: false, content: .text("failed"), state: .delivered)
        do {
            try await vault.commitSignalState(Data([1]), replacing: nil, incoming: msg)
            XCTFail("expected file write failure")
        } catch {}
        let state = await vault.loadSignalStateData()
        let exists = await vault.hasMessage(msgID: "failed")
        XCTAssertNil(state)
        XCTAssertFalse(exists)
    }
}

extension VaultAndClientTests {
    func testRestoreStagesAttachmentsAndKeepsOldVaultOnFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = InMemoryMasterKeyProvider()
        let target = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let old = IdentityKeyGenerator.generateIdentity(displayName: "old")
        let new = IdentityKeyGenerator.generateIdentity(displayName: "new")
        try await target.saveIdentity(old, signalState: Data([1]))
        let path = try await target.writeEncryptedAttachment(blobID: "a", data: Data([1]))
        let file = AttachmentRecord(blobID: "a", kind: .image, fileName: "a", mimeType: "image/png", sizeBytes: 1, localRelativePath: path)
        let msg = ChatMessage(msgID: "photo", conversationID: "peer", isOutgoing: false, content: .image(file), state: .delivered)
        func backup(_ encoded: String) -> BackupArchivePayload {
            BackupArchivePayload(identity: new, contacts: [], messages: [msg], lastAckedSeq: 2,
                                 signalStateData: Data([2]), attachmentDataBase64: [path: encoded])
        }
        do {
            try await target.importBackupPayload(backup("!invalid"))
            XCTFail("invalid attachment should not commit")
        } catch VaultError.invalidPath {}
        let oldID = await target.loadIdentity()
        let oldFile = try await target.readEncryptedAttachment(relativePath: path)
        XCTAssertEqual(oldID?.identity.mailboxID, old.identity.mailboxID)
        XCTAssertEqual(oldFile, Data([1]))
        try await target.importBackupPayload(backup(Data([2]).base64EncodedString()))
        let reopened = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: key)
        let restoredID = await reopened.loadIdentity()
        let restoredFile = try await reopened.readEncryptedAttachment(relativePath: path)
        let restoredState = await reopened.loadSignalStateData()
        XCTAssertEqual(restoredID?.identity.mailboxID, new.identity.mailboxID)
        XCTAssertEqual(restoredFile, Data([2]))
        XCTAssertEqual(restoredState, Data([2]))
    }

    func testDeleteSingleMessageAndPurgeAllMediaCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("easychat-del-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try EncryptedVaultStore(baseDirectory: root, masterKeyProvider: InMemoryMasterKeyProvider())
        let contact = ContactRecord(
            mailboxID: "peer-1",
            displayName: "林夏",
            ed25519PublicKey: Data(repeating: 3, count: 32),
            keyAgreementPublicKey: Data(repeating: 4, count: 32),
            deliveryToken: "dt-1234567890"
        )
        try await vault.upsertContact(contact)
        let imgPath = try await vault.writeEncryptedAttachment(blobID: "b-img", data: Data("IMG".utf8))
        let docPath = try await vault.writeEncryptedAttachment(blobID: "b-doc", data: Data("DOC".utf8))

        try await vault.appendChatMessage(ChatMessage(
            msgID: "m-text",
            conversationID: "peer-1",
            isOutgoing: false,
            content: .text("保留的文本"),
            state: .delivered
        ))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "m-img",
            conversationID: "peer-1",
            isOutgoing: false,
            content: .image(AttachmentRecord(
                blobID: "b-img",
                kind: .image,
                fileName: "a.jpg",
                mimeType: "image/jpeg",
                sizeBytes: 2048,
                localRelativePath: imgPath
            )),
            state: .delivered
        ))
        try await vault.appendChatMessage(ChatMessage(
            msgID: "m-doc",
            conversationID: "peer-1",
            isOutgoing: true,
            content: .document(AttachmentRecord(
                blobID: "b-doc",
                kind: .document,
                fileName: "b.pdf",
                mimeType: "application/pdf",
                sizeBytes: 4096,
                localRelativePath: docPath
            )),
            state: .delivered
        ))

        let freedSingle = try await vault.deleteMessage(msgID: "m-img")
        XCTAssertEqual(freedSingle, 2048)
        let hasDeletedImg = await vault.hasMessage(msgID: "m-img")
        XCTAssertFalse(hasDeletedImg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(imgPath)").path))

        let freedMedia = try await vault.purgeAllMediaCache()
        XCTAssertEqual(freedMedia, 4096)
        let remaining = await vault.chatMessages(conversationID: "peer-1")
        XCTAssertEqual(remaining.map(\.msgID), ["m-text"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments/\(docPath)").path))
    }
}
