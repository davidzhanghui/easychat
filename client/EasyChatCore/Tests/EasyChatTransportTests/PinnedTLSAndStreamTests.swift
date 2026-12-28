import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import Foundation
import XCTest

final class PinnedTLSAndStreamTests: XCTestCase {
    func testCertificatePinNormalizationAndMatching() {
        let fakeCertDER = Data("fake-ecdsa-cert-der-bytes".utf8)
        let shaHex = SHA256.hash(data: fakeCertDER).map { String(format: "%02x", $0) }.joined()
        let colonFormatted = stride(from: 0, to: shaHex.count, by: 2).map { i -> String in
            let start = shaHex.index(shaHex.startIndex, offsetBy: i)
            let end = shaHex.index(start, offsetBy: 2)
            return String(shaHex[start..<end]).uppercased()
        }.joined(separator: ":")

        XCTAssertTrue(PinnedTLSSessionDelegate.matchesPin(certificateDER: fakeCertDER, expectedSHA256Hex: shaHex))
        XCTAssertTrue(PinnedTLSSessionDelegate.matchesPin(certificateDER: fakeCertDER, expectedSHA256Hex: colonFormatted))
        XCTAssertFalse(PinnedTLSSessionDelegate.matchesPin(certificateDER: fakeCertDER, expectedSHA256Hex: String(repeating: "0", count: 64)))
        XCTAssertFalse(PinnedTLSSessionDelegate.matchesPin(certificateDER: fakeCertDER, expectedSHA256Hex: "short"))
    }

    func testChunkedCipherStreamEncodeDecodeRoundTrip() throws {
        let cipher = ChunkedFileCipher(chunkSize: 64)
        let key = ChunkedFileCipher.generateFileKey()
        let input = Data((0..<205).map { UInt8($0 % 253) })

        let chunks = try cipher.encrypt(data: input, fileKey: key, blobID: "stream-001")
        let encoded = cipher.encodeStream(chunks)
        let decoded = try cipher.decodeStream(encoded)
        let restored = try cipher.decrypt(chunks: decoded, fileKey: key, blobID: "stream-001")
        XCTAssertEqual(restored, input)

        // 截断字节流必须报错
        XCTAssertThrowsError(try cipher.decodeStream(encoded.dropLast(5)))
    }
}
