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
}
