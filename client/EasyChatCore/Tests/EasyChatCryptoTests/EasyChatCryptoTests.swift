import EasyChatCrypto
import EasyChatDomain
import XCTest

final class EasyChatCryptoTests: XCTestCase {
    func testSafetyNumberIsSymmetricAndKeySensitive() {
        let keyA = Data(repeating: 0x11, count: 32)
        let keyB = Data(repeating: 0x22, count: 32)
        let keyC = Data(repeating: 0x33, count: 32)

        let fpAB = SafetyNumberGenerator.fingerprint(localPublicKey: keyA, remotePublicKey: keyB)
        let fpBA = SafetyNumberGenerator.fingerprint(localPublicKey: keyB, remotePublicKey: keyA)
        let fpAC = SafetyNumberGenerator.fingerprint(localPublicKey: keyA, remotePublicKey: keyC)

        XCTAssertEqual(fpAB, fpBA)
        XCTAssertNotEqual(fpAB, fpAC)
        XCTAssertEqual(fpAB.components(separatedBy: " · ").count, 4)
    }

    func testChunkedFileCipherRoundTripAndBoundarySizes() throws {
        let cipher = ChunkedFileCipher(chunkSize: 64)
        let key = ChunkedFileCipher.generateFileKey()
        let blobID = "blob-roundtrip-001"

        for length in [0, 1, 63, 64, 65, 200] {
            let input = Data((0..<length).map { UInt8($0 % 251) })
            let chunks = try cipher.encrypt(data: input, fileKey: key, blobID: blobID)
            let output = try cipher.decrypt(chunks: chunks, fileKey: key, blobID: blobID)
            XCTAssertEqual(output, input, "mismatch for length \(length)")
            XCTAssertEqual(chunks.last?.isFinal, true)
        }
    }

    func testChunkedFileCipherRejectsTamperReorderTruncateAndWrongBlob() throws {
        let cipher = ChunkedFileCipher(chunkSize: 32)
        let key = ChunkedFileCipher.generateFileKey()
        let blobID = "blob-security-001"
        let input = Data(repeating: 0x5A, count: 80)

        let chunks = try cipher.encrypt(data: input, fileKey: key, blobID: blobID)
        XCTAssertEqual(chunks.count, 3)

        // 1. 篡改任意密文字节
        var tamperedBytes = chunks[1].combined
        tamperedBytes[tamperedBytes.count - 1] ^= 0xFF
        var tampered = chunks
        tampered[1] = EncryptedChunk(index: 1, isFinal: false, combined: tamperedBytes)
        XCTAssertThrowsError(try cipher.decrypt(chunks: tampered, fileKey: key, blobID: blobID))

        // 2. 交换切片顺序
        let reordered = [chunks[1], chunks[0], chunks[2]]
        XCTAssertThrowsError(try cipher.decrypt(chunks: reordered, fileKey: key, blobID: blobID))

        // 3. 截断末尾分片
        let truncated = Array(chunks.prefix(2))
        XCTAssertThrowsError(try cipher.decrypt(chunks: truncated, fileKey: key, blobID: blobID))

        // 4. 跨文件替换 blobID
        XCTAssertThrowsError(try cipher.decrypt(chunks: chunks, fileKey: key, blobID: "blob-other-999"))
    }

    func testContractSignalEngineRoundTrip() async throws {
        let alice = ContractSignalSessionEngine()
        let bob = ContractSignalSessionEngine()
        let shared = Data(repeating: 0xAB, count: 32)

        await alice.installTestSharedKey(shared, for: "bob")
        await bob.installTestSharedKey(shared, for: "bob")

        let secret = Data("hello easychat E2EE".utf8)
        let c1 = try await alice.encrypt(plaintext: secret, for: "bob")
        let c2 = try await alice.encrypt(plaintext: secret, for: "bob")

        XCTAssertEqual(c1.type, .preKeySignal)
        XCTAssertEqual(c2.type, .signal)
        XCTAssertFalse(c1.body.range(of: secret) != nil)

        let p1 = try await bob.decrypt(ciphertext: c1, from: "bob")
        let p2 = try await bob.decrypt(ciphertext: c2, from: "bob")
        XCTAssertEqual(p1, secret)
        XCTAssertEqual(p2, secret)

        await alice.deleteSession(for: "bob")
        do {
            _ = try await alice.encrypt(plaintext: secret, for: "bob")
            XCTFail("expected sessionNotEstablished after deleteSession")
        } catch SignalEngineError.sessionNotEstablished {}
    }

    func testSliceEncodedStreamBoundarySizes() throws {
        let chunkSize = Int(EasyChatLimits.chunkSizeBytes)
        let cipher = ChunkedFileCipher(chunkSize: chunkSize)
        let key = ChunkedFileCipher.generateFileKey()

        let cases: [(name: String, size: Int, expectedParts: Int)] = [
            ("7KB", 7 * 1024, 1),
            ("exact10MiB", chunkSize, 1),
            ("10MiBPlus1", chunkSize + 1, 2),
            ("12MiB", 12 * 1024 * 1024, 2),
        ]

        for tc in cases {
            let input = Data(repeating: 0x3C, count: tc.size)
            let blobID = "blob-slice-\(tc.name)"
            let chunks = try cipher.encrypt(data: input, fileKey: key, blobID: blobID)
            let streamData = cipher.encodeStream(chunks)
            let slices = cipher.sliceEncodedStream(streamData, partCount: tc.expectedParts)

            XCTAssertEqual(slices.count, tc.expectedParts, "slice count mismatch for \(tc.name)")
            if tc.expectedParts > 1 {
                for idx in 0..<(tc.expectedParts - 1) {
                    XCTAssertEqual(slices[idx].count, chunkSize, "non-final slice \(idx) must be exact chunkSize for \(tc.name)")
                }
            }
            var reassembled = Data()
            for s in slices {
                reassembled.append(s)
            }
            XCTAssertEqual(reassembled.count, streamData.count, "reassembled byte count mismatch for \(tc.name)")

            let decoded = try cipher.decodeStream(reassembled)
            let restored = try cipher.decrypt(chunks: decoded, fileKey: key, blobID: blobID)
            XCTAssertEqual(restored, input, "plaintext mismatch for \(tc.name)")
        }
    }

    func testWireAttachmentPayloadCodableRoundTrip() throws {
        let key = ChunkedFileCipher.generateFileKey()
        let sha = Data(repeating: 0x7E, count: 32)
        let payload = WireAttachmentPayload(
            blobID: "blob-wire-001",
            kind: .video,
            fileName: "demo.mp4",
            mimeType: "video/mp4",
            sizeBytes: 6_291_456,
            durationSeconds: 12.5,
            fileKey: key,
            fileSHA256: sha,
            chunkSize: EasyChatLimits.chunkSizeBytes
        )
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(WireAttachmentPayload.self, from: encoded)
        XCTAssertEqual(decoded, payload)

        // 确保纯文本 MessageContent 不会被误判为 WireAttachmentPayload
        let textData = try JSONEncoder().encode(MessageContent.text("你好，轻聊"))
        XCTAssertNil(try? JSONDecoder().decode(WireAttachmentPayload.self, from: textData))
    }
}
