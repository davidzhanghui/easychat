import EasyChatCrypto
import EasyChatDomain
import XCTest

final class LibSignalRealTests: XCTestCase {
    func testOfficialLibSignalPQXDHAndDoubleRatchetRoundTrip() async throws {
        #if canImport(LibSignalClient)
        XCTAssertTrue(LibSignalSessionAdapter.isOfficialLibSignalLinked)

        let alice = try LibSignalSessionAdapter(localMailboxID: "alice-mailbox-001")
        let bob = try LibSignalSessionAdapter(localMailboxID: "bob-mailbox-001")

        let bobBundle = try await bob.generatePublishedBundle()
        try await alice.establishSession(with: bobBundle)

        // 首条消息为 PreKeySignalMessage（含 Kyber1024 PQXDH）
        let firstPlain = Data("Hello Bob via real libsignal v0.110.0!".utf8)
        let c1 = try await alice.encrypt(plaintext: firstPlain, for: "bob-mailbox-001")
        XCTAssertEqual(c1.type, .preKeySignal)
        XCTAssertNil(c1.body.range(of: firstPlain))

        let p1 = try await bob.decrypt(ciphertext: c1, from: "alice-mailbox-001")
        XCTAssertEqual(p1, firstPlain)

        // Bob 回复后自动切换 Double Ratchet SignalMessage
        let replyPlain = Data("Reply from Bob on macOS libsignal!".utf8)
        let c2 = try await bob.encrypt(plaintext: replyPlain, for: "alice-mailbox-001")
        let p2 = try await alice.decrypt(ciphertext: c2, from: "bob-mailbox-001")
        XCTAssertEqual(p2, replyPlain)

        // 连续发送并篡改拦截校验
        let c3 = try await alice.encrypt(plaintext: Data("ratchet-step-2".utf8), for: "bob-mailbox-001")
        XCTAssertEqual(c3.type, .signal)
        var tampered = c3.body
        tampered[tampered.count - 1] ^= 0xFF
        do {
            _ = try await bob.decrypt(ciphertext: SignalCiphertext(type: c3.type, body: tampered), from: "alice-mailbox-001")
            XCTFail("tampered libsignal ciphertext must be rejected")
        } catch {
            // expected
        }
        let p3 = try await bob.decrypt(ciphertext: c3, from: "alice-mailbox-001")
        XCTAssertEqual(String(data: p3, encoding: .utf8), "ratchet-step-2")
        #else
        throw XCTSkip("LibSignalClient not linked in this build configuration")
        #endif
    }

    func testOfficialLibSignalPersistenceAndRollback() async throws {
        #if canImport(LibSignalClient)
        let alice = try LibSignalSessionAdapter(localMailboxID: "alice-persist")
        let bob = try LibSignalSessionAdapter(localMailboxID: "bob-persist")

        let (bobBundle, otpks) = try await bob.generatePublishedBundle(oneTimeKeyCount: 4)
        XCTAssertEqual(otpks.count, 4)
        XCTAssertNotNil(bobBundle.kyberPreKeyID)
        try await alice.establishSession(with: bobBundle)
        let aliceHasSession = await alice.hasSession(for: "bob-persist")
        XCTAssertTrue(aliceHasSession)

        // 导出双端状态，模拟 App 重启重建实例
        let aliceState1 = try await alice.exportState()
        let bobState1 = try await bob.exportState()

        let aliceRestarted = try LibSignalSessionAdapter(localMailboxID: "alice-persist", persistedState: aliceState1)
        let bobRestarted = try LibSignalSessionAdapter(localMailboxID: "bob-persist", persistedState: bobState1)
        let restartedHasSession = await aliceRestarted.hasSession(for: "bob-persist")
        XCTAssertTrue(restartedHasSession)

        let msg1 = Data("persisted-pqxdh-msg-1".utf8)
        let c1 = try await aliceRestarted.encrypt(plaintext: msg1, for: "bob-persist")

        // 模拟 Bob 解密后下游 R2 失败，回滚到接收前状态后再重试解密必须成功
        let bobPreState = try await bobRestarted.exportState()
        let firstDec = try await bobRestarted.decrypt(ciphertext: c1, from: "alice-persist")
        XCTAssertEqual(firstDec, msg1)
        try await bobRestarted.restoreState(bobPreState)
        let retryDec = try await bobRestarted.decrypt(ciphertext: c1, from: "alice-persist")
        XCTAssertEqual(retryDec, msg1)

        // 验证双方棘轮持续正常推进
        let c2 = try await bobRestarted.encrypt(plaintext: Data("bob-reply".utf8), for: "alice-persist")
        let p2 = try await aliceRestarted.decrypt(ciphertext: c2, from: "bob-persist")
        XCTAssertEqual(String(data: p2, encoding: .utf8), "bob-reply")
        #else
        throw XCTSkip("LibSignalClient not linked in this build configuration")
        #endif
    }

    func testLegacySchemaV1SignalStateMigratesToV2() async throws {
        #if canImport(LibSignalClient)
        let alice = try LibSignalSessionAdapter(localMailboxID: "alice-v1")
        let bob = try LibSignalSessionAdapter(localMailboxID: "bob-v1")
        let bobBundle = try await bob.generatePublishedBundle()
        try await alice.establishSession(with: bobBundle)

        let v2Data = try await alice.exportState()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: v2Data) as? [String: Any])
        json["schemaVersion"] = 1
        json.removeValue(forKey: "localMailboxID")
        let v1Data = try JSONSerialization.data(withJSONObject: json)

        let migrated = try LibSignalSessionAdapter(localMailboxID: "alice-v1", persistedState: v1Data)
        let hasSession = await migrated.hasSession(for: "bob-v1")
        XCTAssertTrue(hasSession)

        let upgradedData = try await migrated.exportState()
        let upgradedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: upgradedData) as? [String: Any])
        XCTAssertEqual(upgradedJSON["schemaVersion"] as? Int, 2)
        XCTAssertEqual(upgradedJSON["localMailboxID"] as? String, "alice-v1")
        XCTAssertThrowsError(try LibSignalSessionAdapter(localMailboxID: "other-user", persistedState: upgradedData))
        #else
        throw XCTSkip("LibSignalClient not linked in this build configuration")
        #endif
    }

    func testDeleteSessionClearsPeerRatchetAndAllowsReEstablish() async throws {
        #if canImport(LibSignalClient)
        let alice = try LibSignalSessionAdapter(localMailboxID: "alice-del")
        let bob = try LibSignalSessionAdapter(localMailboxID: "bob-del")
        let bobBundle1 = try await bob.generatePublishedBundle()
        try await alice.establishSession(with: bobBundle1)

        var aliceHas = await alice.hasSession(for: "bob-del")
        XCTAssertTrue(aliceHas)

        let c1 = try await alice.encrypt(plaintext: Data("before-delete".utf8), for: "bob-del")
        let p1 = try await bob.decrypt(ciphertext: c1, from: "alice-del")
        XCTAssertEqual(String(data: p1, encoding: .utf8), "before-delete")

        await alice.deleteSession(for: "bob-del")
        aliceHas = await alice.hasSession(for: "bob-del")
        XCTAssertFalse(aliceHas)

        // 删除后不能继续加密，必须重新建链
        do {
            _ = try await alice.encrypt(plaintext: Data("should-fail".utf8), for: "bob-del")
            XCTFail("删除会话后应无法继续使用旧会话加密")
        } catch {}

        // 模拟对方重新配对（甚至更换身份密钥）后可重新建链通信
        let bobNew = try LibSignalSessionAdapter(localMailboxID: "bob-del")
        let bobBundle2 = try await bobNew.generatePublishedBundle()
        try await alice.establishSession(with: bobBundle2)
        aliceHas = await alice.hasSession(for: "bob-del")
        XCTAssertTrue(aliceHas)

        let c2 = try await alice.encrypt(plaintext: Data("after-re-pair".utf8), for: "bob-del")
        let p2 = try await bobNew.decrypt(ciphertext: c2, from: "alice-del")
        XCTAssertEqual(String(data: p2, encoding: .utf8), "after-re-pair")
        #else
        throw XCTSkip("LibSignalClient not linked in this build configuration")
        #endif
    }
}
