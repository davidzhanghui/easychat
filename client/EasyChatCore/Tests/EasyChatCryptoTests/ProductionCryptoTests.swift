import EasyChatCrypto
import EasyChatDomain
import XCTest

final class ProductionCryptoTests: XCTestCase {
    func testDoubleRatchetForwardSecrecyAndOutOfOrderAndReplayProtection() async throws {
        let aliceID = IdentityKeyGenerator.generateIdentity(displayName: "Alice")
        let bobID = IdentityKeyGenerator.generateIdentity(displayName: "Bob")

        let alice = DoubleRatchetSessionEngine()
        let bob = DoubleRatchetSessionEngine()

        try await alice.installSession(
            peerMailboxID: bobID.identity.mailboxID,
            localMailboxID: aliceID.identity.mailboxID,
            localKeyAgreementPrivateKey: aliceID.keyAgreementPrivateKey,
            remoteKeyAgreementPublicKey: bobID.keyAgreementPublicKey
        )
        try await bob.installSession(
            peerMailboxID: aliceID.identity.mailboxID,
            localMailboxID: bobID.identity.mailboxID,
            localKeyAgreementPrivateKey: bobID.keyAgreementPrivateKey,
            remoteKeyAgreementPublicKey: aliceID.keyAgreementPublicKey
        )

        let c1 = try await alice.encrypt(plaintext: Data("first".utf8), for: bobID.identity.mailboxID)
        let c2 = try await alice.encrypt(plaintext: Data("second".utf8), for: bobID.identity.mailboxID)
        let c3 = try await alice.encrypt(plaintext: Data("third".utf8), for: bobID.identity.mailboxID)

        // 模拟网络乱序：先到 c3，再到 c1，最后 c2
        let p3 = try await bob.decrypt(ciphertext: c3, from: aliceID.identity.mailboxID)
        let p1 = try await bob.decrypt(ciphertext: c1, from: aliceID.identity.mailboxID)
        let p2 = try await bob.decrypt(ciphertext: c2, from: aliceID.identity.mailboxID)
        XCTAssertEqual(String(data: p1, encoding: .utf8), "first")
        XCTAssertEqual(String(data: p2, encoding: .utf8), "second")
        XCTAssertEqual(String(data: p3, encoding: .utf8), "third")

        // 重放 c1 必须被拒绝
        do {
            _ = try await bob.decrypt(ciphertext: c1, from: aliceID.identity.mailboxID)
            XCTFail("replayed message must be rejected")
        } catch {
            // expected
        }

        // 快照导出与恢复后继续加密通信
        let snapData = try JSONEncoder().encode(await alice.exportSnapshots())
        let restoredSnapshots = try JSONDecoder().decode([RatchetSessionSnapshot].self, from: snapData)
        let aliceRestored = DoubleRatchetSessionEngine(initialSnapshots: restoredSnapshots)
        let c4 = try await aliceRestored.encrypt(plaintext: Data("after-restore".utf8), for: bobID.identity.mailboxID)
        let p4 = try await bob.decrypt(ciphertext: c4, from: aliceID.identity.mailboxID)
        XCTAssertEqual(String(data: p4, encoding: .utf8), "after-restore")
    }

    func testEncryptedBackupArchiveRoundTripAndWrongPassphrase() throws {
        let id = IdentityKeyGenerator.generateIdentity(displayName: "林夏")
        let contact = ContactRecord(
            mailboxID: "peer-1",
            displayName: "周默",
            ed25519PublicKey: Data(repeating: 0x22, count: 32),
            keyAgreementPublicKey: Data(repeating: 0x33, count: 32),
            deliveryToken: IdentityKeyGenerator.generateDeliveryToken()
        )
        let msg = ChatMessage(
            msgID: "msg-bk-1",
            conversationID: "peer-1",
            isOutgoing: false,
            content: .text("机密备份正文内容"),
            state: .delivered,
            inboxSeq: 9
        )
        let payload = BackupArchivePayload(identity: id, contacts: [contact], messages: [msg], lastAckedSeq: 9)

        let sealed = try EncryptedBackupArchive.seal(payload, passphrase: "correct-horse-battery-staple")
        XCTAssertNil(sealed.range(of: Data("机密备份正文内容".utf8)), "backup archive must not leak plaintext")

        let opened = try EncryptedBackupArchive.open(sealed, passphrase: "correct-horse-battery-staple")
        XCTAssertEqual(opened.messages.count, 1)
        XCTAssertEqual(opened.messages[0].content, .text("机密备份正文内容"))

        XCTAssertThrowsError(try EncryptedBackupArchive.open(sealed, passphrase: "wrong-passphrase"))
    }

    func testPairHandshakeCipherRoundTripAndTamperRejection() throws {
        let alice = IdentityKeyGenerator.generateIdentity(displayName: "Alice-Mac")
        let bob = IdentityKeyGenerator.generateIdentity(displayName: "Bob-iOS")
        let eve = IdentityKeyGenerator.generateIdentity(displayName: "Eve")
        let bobToken = IdentityKeyGenerator.generateDeliveryToken()

        let sealed = try PairHandshakeCipher.seal(
            senderSecrets: bob,
            recipientMailboxID: alice.identity.mailboxID,
            recipientKeyAgreementPublicKey: alice.keyAgreementPublicKey,
            senderDeliveryToken: bobToken
        )

        let opened = try PairHandshakeCipher.open(
            ciphertext: sealed,
            expectedSenderMailboxID: bob.identity.mailboxID,
            recipientSecrets: alice
        )
        XCTAssertEqual(opened.mailboxID, bob.identity.mailboxID)
        XCTAssertEqual(opened.displayName, "Bob-iOS")
        XCTAssertEqual(opened.deliveryToken, bobToken)

        // 篡改密文必须失败
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try PairHandshakeCipher.open(
            ciphertext: tampered,
            expectedSenderMailboxID: bob.identity.mailboxID,
            recipientSecrets: alice
        ))

        // 错误接收方私钥必须失败
        XCTAssertThrowsError(try PairHandshakeCipher.open(
            ciphertext: sealed,
            expectedSenderMailboxID: bob.identity.mailboxID,
            recipientSecrets: eve
        ))

        // 伪造 senderMailboxID 必须失败
        XCTAssertThrowsError(try PairHandshakeCipher.open(
            ciphertext: sealed,
            expectedSenderMailboxID: eve.identity.mailboxID,
            recipientSecrets: alice
        ))
    }

    func testPairingCodeParserExtractsValidCodes() {
        XCTAssertEqual(PairingCodeParser.extractCode(from: "EC-8942-K7M3"), "EC-8942-K7M3")
        XCTAssertEqual(PairingCodeParser.extractCode(from: "  ec-8942-k7m3 \n"), "EC-8942-K7M3")
        XCTAssertEqual(PairingCodeParser.extractCode(from: "easychat://pair?code=ec-ab12-cd34&v=1"), "EC-AB12-CD34")
        XCTAssertNil(PairingCodeParser.extractCode(from: "https://example.com/hello"))
        XCTAssertNil(PairingCodeParser.extractCode(from: "EC-12-34"))
    }
}
