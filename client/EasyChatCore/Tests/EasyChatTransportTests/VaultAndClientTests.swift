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
