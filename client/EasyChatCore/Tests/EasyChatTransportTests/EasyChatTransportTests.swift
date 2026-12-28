import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import XCTest

private enum MockTransportError: Error {
    case transientNetworkFailure
}

private actor MockRelayTransport: RelayTransportClient {
    var shouldFailNextSend = false
    var sentEnvelopes: [RelayEnvelope] = []
    var acked: [(Int64, String)] = []
    var serverQueue: [RelayEnvelope] = []
    private var nextSeq: Int64 = 1

    func setFailNextSend(_ value: Bool) {
        shouldFailNextSend = value
    }

    func enqueueOnServer(_ env: RelayEnvelope) {
        serverQueue.append(env)
    }

    func sendEnvelope(_ envelope: RelayEnvelope, deliveryToken: String) async throws -> RelayAckResult {
        if shouldFailNextSend {
            shouldFailNextSend = false
            throw MockTransportError.transientNetworkFailure
        }
        if let existing = sentEnvelopes.first(where: { $0.msgID == envelope.msgID }) {
            return RelayAckResult(msgID: envelope.msgID, inboxSeq: existing.inboxSeq, duplicate: true)
        }
        let seq = nextSeq
        nextSeq += 1
        let stored = RelayEnvelope(
            msgID: envelope.msgID,
            recipientMailboxID: envelope.recipientMailboxID,
            senderMailboxID: envelope.senderMailboxID,
            messageType: envelope.messageType,
            ciphertext: envelope.ciphertext,
            attachmentKey: envelope.attachmentKey,
            inboxSeq: seq
        )
        sentEnvelopes.append(stored)
        return RelayAckResult(msgID: envelope.msgID, inboxSeq: seq, duplicate: false)
    }

    func pullSince(afterSeq: Int64, limit: Int) async throws -> [RelayEnvelope] {
        Array(serverQueue.filter { $0.inboxSeq > afterSeq }.sorted { $0.inboxSeq < $1.inboxSeq }.prefix(limit))
    }

    func ackAndDestroy(inboxSeq: Int64, msgID: String) async throws {
        acked.append((inboxSeq, msgID))
        serverQueue.removeAll { $0.inboxSeq == inboxSeq && $0.msgID == msgID }
    }
}

final class EasyChatTransportTests: XCTestCase {
    func testOutboxRetriesIdempotentlyAfterTransientFailure() async throws {
        let store = InMemoryMessageStore()
        let crypto = ContractSignalSessionEngine()
        await crypto.installTestSharedKey(Data(repeating: 0x07, count: 32), for: "bob")
        let transport = MockRelayTransport()
        await transport.setFailNextSend(true)

        let coordinator = ReliableDeliveryCoordinator(
            localMailboxID: "alice",
            store: store,
            crypto: crypto,
            transport: transport
        )
        let bob = Contact(mailboxID: "bob", displayName: "Bob", identityPublicKey: Data(repeating: 2, count: 32), deliveryToken: "dt-001")

        do {
            try await coordinator.enqueueAndSend(msgID: "m-retry-1", plaintext: Data("hi".utf8), to: bob)
            XCTFail("expected first send to fail")
        } catch {
            // 预期首次发送失败
        }

        let pendingBefore = try await store.pendingOutgoing()
        XCTAssertEqual(pendingBefore.map(\.msgID), ["m-retry-1"])

        await coordinator.retryPendingOutgoing(contacts: ["bob": bob])

        let pendingAfter = try await store.pendingOutgoing()
        XCTAssertTrue(pendingAfter.isEmpty)
        let sentCount = await transport.sentEnvelopes.count
        XCTAssertEqual(sentCount, 1)
    }

    func testPersistBeforeAckGuaranteeAndDeduplication() async throws {
        let aliceCrypto = ContractSignalSessionEngine()
        let bobCrypto = ContractSignalSessionEngine()
        let shared = Data(repeating: 0x55, count: 32)
        await aliceCrypto.installTestSharedKey(shared, for: "alice")
        await bobCrypto.installTestSharedKey(shared, for: "alice")

        let bobStore = InMemoryMessageStore()
        let transport = MockRelayTransport()
        let coordinator = ReliableDeliveryCoordinator(
            localMailboxID: "bob",
            store: bobStore,
            crypto: bobCrypto,
            transport: transport
        )

        let c1 = try await aliceCrypto.encrypt(plaintext: Data("msg-one".utf8), for: "alice")
        let env1 = RelayEnvelope(
            msgID: "incoming-1",
            recipientMailboxID: "bob",
            senderMailboxID: "alice",
            messageType: c1.type,
            ciphertext: c1.body,
            inboxSeq: 10
        )

        // 模拟本地写盘失败：绝不能发送 ClientAck
        await bobStore.setFailNextIncomingWrite(true)
        do {
            _ = try await coordinator.handleIncoming(env1)
            XCTFail("expected store write failure")
        } catch {
            let ackedCount = await transport.acked.count
            XCTAssertEqual(ackedCount, 0, "must never ACK before local persistence succeeds")
        }

        // 重试成功落盘后才发出 ACK
        let inserted = try await coordinator.handleIncoming(env1)
        XCTAssertTrue(inserted)
        let ackedAfter = await transport.acked
        XCTAssertEqual(ackedAfter.count, 1)
        XCTAssertEqual(ackedAfter[0].1, "incoming-1")

        // 重复收到同一 msg_id：本地不重复插入，但补发 ACK
        let dupInserted = try await coordinator.handleIncoming(env1)
        XCTAssertFalse(dupInserted)
        let msgs = try await bobStore.allMessages(conversationID: "alice")
        XCTAssertEqual(msgs.count, 1)
    }

    func testSyncMissingMessagesPullsInOrder() async throws {
        let aliceCrypto = ContractSignalSessionEngine()
        let bobCrypto = ContractSignalSessionEngine()
        let shared = Data(repeating: 0x77, count: 32)
        await aliceCrypto.installTestSharedKey(shared, for: "alice")
        await bobCrypto.installTestSharedKey(shared, for: "alice")

        let transport = MockRelayTransport()
        for seq in Int64(1)...Int64(3) {
            let c = try await aliceCrypto.encrypt(plaintext: Data("p-\(seq)".utf8), for: "alice")
            await transport.enqueueOnServer(RelayEnvelope(
                msgID: "seq-\(seq)",
                recipientMailboxID: "bob",
                senderMailboxID: "alice",
                messageType: c.type,
                ciphertext: c.body,
                inboxSeq: seq
            ))
        }

        let bobStore = InMemoryMessageStore()
        let coordinator = ReliableDeliveryCoordinator(
            localMailboxID: "bob",
            store: bobStore,
            crypto: bobCrypto,
            transport: transport
        )
        let count = try await coordinator.syncMissingMessages(pageSize: 2)
        XCTAssertEqual(count, 3)
        let lastSeq = try await bobStore.lastAckedSeq()
        XCTAssertEqual(lastSeq, 3)
        let remaining = await transport.serverQueue.count
        XCTAssertEqual(remaining, 0)
    }

    func testMultipartUploadPlan() throws {
        let videoPlan = try MultipartUploadPlan(kind: .video, totalBytes: 200 * 1024 * 1024)
        XCTAssertEqual(videoPlan.partCount, 20)
        XCTAssertThrowsError(try MultipartUploadPlan(kind: .document, totalBytes: 51 * 1024 * 1024))
    }
}
