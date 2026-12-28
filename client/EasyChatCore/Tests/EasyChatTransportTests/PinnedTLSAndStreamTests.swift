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
        XCTAssertTrue(PinnedTLSSessionDelegate.matchesPin(certificateDER: fakeCertDER, expectedSHA256Hex: "\n\t \(colonFormatted) \r\n"))
        XCTAssertEqual(PinnedTLSSessionDelegate.normalizeHex(" AB:CD\t\n EF\u{00A0}12 "), "abcdef12")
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

    func testR2RangeDownloadAssemblyAndRetryOnSecureConnectionFailure() async throws {
        let payload = Data((0..<250).map { UInt8(($0 * 7) % 251) })
        let lock = NSLock()
        var rangeAttempts: [String: Int] = [:]

        MockR2URLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/ranged" {
                let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
                let attempt: Int = lock.withLock {
                    let next = (rangeAttempts[rangeHeader] ?? 0) + 1
                    rangeAttempts[rangeHeader] = next
                    return next
                }
                if rangeHeader == "bytes=100-199", attempt == 1 {
                    throw URLError(.secureConnectionFailed)
                }
                let trimmed = rangeHeader.replacingOccurrences(of: "bytes=", with: "")
                let bounds = trimmed.split(separator: "-").compactMap { Int($0) }
                let start = bounds[0]
                let end = min(bounds[1], payload.count - 1)
                let slice = payload.subdata(in: start..<(end + 1))
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes \(start)-\(end)/\(payload.count)"]
                )!
                return (resp, slice)
            }
            if url.path == "/plain200" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, payload)
            }
            XCTFail("unexpected path: \(url.path)")
            throw URLError(.badURL)
        }
        defer { MockR2URLProtocol.handler = nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockR2URLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        let client = URLSessionRelayClient(baseURLString: "https://relay.example.local", session: mockSession)

        let assembled = try await client.downloadEncryptedObject(
            from: "https://r2.example.local/ranged",
            rangeChunkSize: 100
        )
        XCTAssertEqual(assembled, payload)
        XCTAssertEqual(rangeAttempts["bytes=100-199"], 2)

        let plain = try await client.downloadEncryptedObject(
            from: "https://r2.example.local/plain200",
            rangeChunkSize: 100
        )
        XCTAssertEqual(plain, payload)
    }

    func testR2UploadPartRetriesOnNetworkConnectionLost() async throws {
        let lock = NSLock()
        var uploadAttempts = 0

        MockR2URLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let attempt = lock.withLock {
                uploadAttempts += 1
                return uploadAttempts
            }
            if attempt == 1 {
                throw URLError(.networkConnectionLost)
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"abc123etag\""]
            )!
            return (resp, Data())
        }
        defer { MockR2URLProtocol.handler = nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockR2URLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        let client = URLSessionRelayClient(baseURLString: "https://relay.example.local", session: mockSession)

        let result = try await client.uploadEncryptedPart(
            urlString: "https://r2.example.local/upload-part-1",
            data: Data("encrypted-part".utf8),
            partNumber: 1
        )
        XCTAssertEqual(result.part_number, 1)
        XCTAssertEqual(result.etag, "abc123etag")
        XCTAssertEqual(uploadAttempts, 2)
    }

    func testRelayURLSecurityPolicyBlocksPublicHTTPAndAllowsLocalAndHTTPS() {
        let allowed = [
            "https://107.172.102.182:8088",
            "https://relay.example.com",
            "wss://107.172.102.182:8088/v1/ws",
            "http://127.0.0.1:8080",
            "http://localhost:8080",
            "http://[::1]:8080",
            "http://192.168.1.10:8080",
            "http://10.0.0.2:8080",
            "http://172.16.5.1:8080",
            "http://macbook.local:8080",
        ]
        for raw in allowed {
            let url = URL(string: raw)!
            XCTAssertTrue(URLSessionRelayClient.isAllowedRelayURL(url), "expected allowed: \(raw)")
        }

        let denied = [
            "http://107.172.102.182:8088",
            "http://relay.example.com",
            "ws://107.172.102.182:8088/v1/ws",
            "http://172.32.0.1:8080",
            "ftp://127.0.0.1:8080",
        ]
        for raw in denied {
            let url = URL(string: raw)!
            XCTAssertFalse(URLSessionRelayClient.isAllowedRelayURL(url), "expected denied: \(raw)")
        }
    }
}

private final class MockR2URLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
