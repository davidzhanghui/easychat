import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import Foundation
import XCTest

final class StreamingSecurityTests: XCTestCase {
    func testStreamingFileCipherRoundTripBoundariesAndTamperRejection() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("easychat-stream-cipher-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let cipher = ChunkedFileCipher(chunkSize: 64 * 1024)
        let key = ChunkedFileCipher.generateFileKey()
        let blobID = "0123456789abcdef0123456789abcdef"

        for size in [0, 1, 64 * 1024 - 1, 64 * 1024, 64 * 1024 + 1, 160 * 1024 + 7] {
            let inputURL = dir.appendingPathComponent("in-\(size).bin")
            let encURL = dir.appendingPathComponent("enc-\(size).bin")
            let decURL = dir.appendingPathComponent("dec-\(size).bin")
            let payload = Data((0..<size).map { UInt8(($0 * 13) % 251) })
            try payload.write(to: inputURL)

            let encRes = try cipher.encryptFile(at: inputURL, to: encURL, fileKey: key, blobID: blobID)
            XCTAssertEqual(encRes.plaintextSize, Int64(size))
            let expectedTotal = expectedCiphertextBytes(plaintextSize: max(Int64(size), 1), chunkSize: 64 * 1024)
            if size > 0 {
                XCTAssertEqual(encRes.ciphertextSize, expectedTotal)
            }
            let expectedHash = Data(SHA256.hash(data: payload))
            XCTAssertEqual(encRes.sha256, expectedHash)

            let decRes = try cipher.decryptFile(
                at: encURL,
                to: decURL,
                fileKey: key,
                blobID: blobID,
                expectedSHA256: encRes.sha256,
                maxPlaintextBytes: Int64(size)
            )
            XCTAssertEqual(decRes.plaintextSize, Int64(size))
            XCTAssertEqual(decRes.sha256, expectedHash)
            XCTAssertEqual(try Data(contentsOf: decURL), payload)
        }

        // 篡改密文与超限上限必须拒绝并自动清理输出文件
        let sampleIn = dir.appendingPathComponent("tamper-in.bin")
        let sampleEnc = dir.appendingPathComponent("tamper-enc.bin")
        let sampleDec = dir.appendingPathComponent("tamper-dec.bin")
        let raw = Data(repeating: 0x42, count: 1024)
        try raw.write(to: sampleIn)
        let encRes = try cipher.encryptFile(at: sampleIn, to: sampleEnc, fileKey: key, blobID: blobID)

        // 超出 maxPlaintextBytes 必须报错并删输出文件
        XCTAssertThrowsError(try cipher.decryptFile(
            at: sampleEnc,
            to: sampleDec,
            fileKey: key,
            blobID: blobID,
            expectedSHA256: encRes.sha256,
            maxPlaintextBytes: 100
        ))
        XCTAssertFalse(fm.fileExists(atPath: sampleDec.path))

        // 篡改最后一个字节必须报错并删输出文件
        var corrupted = try Data(contentsOf: sampleEnc)
        corrupted[corrupted.count - 1] ^= 0xFF
        try corrupted.write(to: sampleEnc)
        XCTAssertThrowsError(try cipher.decryptFile(at: sampleEnc, to: sampleDec, fileKey: key, blobID: blobID))
        XCTAssertFalse(fm.fileExists(atPath: sampleDec.path))
    }

    func testEncryptedVaultStreamingBlobAndLegacyCompatibility() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("easychat-vault-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }

        let vault = try EncryptedVaultStore(baseDirectory: dir, masterKeyProvider: InMemoryMasterKeyProvider())
        let totalSize = 5 * 1024 * 1024 + 123
        let pattern = Data((0..<253).map { UInt8($0) })
        var largeData = Data(capacity: totalSize)
        while largeData.count + pattern.count <= totalSize {
            largeData.append(pattern)
        }
        largeData.append(pattern.prefix(totalSize - largeData.count))
        let srcURL = dir.appendingPathComponent("source.bin")
        let dstURL = dir.appendingPathComponent("restored.bin")
        try largeData.write(to: srcURL)

        let streamRel = try await vault.writeEncryptedAttachment(blobID: "stream-blob-1", fromFile: srcURL)
        let diskBytes = try Data(contentsOf: dir.appendingPathComponent("attachments/\(streamRel)"))
        XCTAssertEqual(diskBytes.prefix(5), Data("ECVB1".utf8))
        XCTAssertNotEqual(diskBytes, largeData)

        let readBack = try await vault.readEncryptedAttachment(relativePath: streamRel)
        XCTAssertEqual(readBack, largeData)

        try await vault.decryptAttachment(relativePath: streamRel, toFile: dstURL)
        XCTAssertEqual(try Data(contentsOf: dstURL), largeData)

        // 验证旧单块格式仍可正常读取
        let legacyData = Data("legacy-single-blob".utf8)
        let legacyRel = try await vault.writeEncryptedAttachment(blobID: "legacy-blob-1", data: legacyData)
        let legacyRead = try await vault.readEncryptedAttachment(relativePath: legacyRel)
        XCTAssertEqual(legacyRead, legacyData)
    }

    func testStreamingR2DownloadEnforcesMaxBytesAndCleansTempFile() async throws {
        let fm = FileManager.default
        let destURL = fm.temporaryDirectory.appendingPathComponent("easychat-dl-test-\(UUID().uuidString).bin")
        defer { try? fm.removeItem(at: destURL) }

        let payload = Data((0..<250).map { UInt8($0 % 251) })
        StreamMockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let range = request.value(forHTTPHeaderField: "Range") ?? ""
            if range.hasPrefix("bytes=") {
                let bounds = range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-").compactMap { Int($0) }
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
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, payload)
        }
        defer { StreamMockURLProtocol.handler = nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StreamMockURLProtocol.self]
        let client = URLSessionRelayClient(baseURLString: "https://relay.example.local", session: URLSession(configuration: cfg))

        // 超限必须拒绝并删除临时落盘文件
        do {
            _ = try await client.downloadEncryptedObject(
                from: "https://r2.example.local/obj",
                to: destURL,
                expectedMaxBytes: 100,
                rangeChunkSize: 80
            )
            XCTFail("expected size limit rejection")
        } catch {
            XCTAssertFalse(fm.fileExists(atPath: destURL.path))
        }

        // 正常落盘组装
        let written = try await client.downloadEncryptedObject(
            from: "https://r2.example.local/obj",
            to: destURL,
            expectedMaxBytes: 250,
            rangeChunkSize: 80
        )
        XCTAssertEqual(written, 250)
        XCTAssertEqual(try Data(contentsOf: destURL), payload)
    }

    func testRelayClientExpectedPartByteRangesMatchProtocol() {
        let chunk = Int64(EasyChatLimits.chunkSizeBytes)
        let cipher = ChunkedFileCipher(chunkSize: Int(chunk))

        let total50M = expectedCiphertextBytes(plaintextSize: 50 * 1024 * 1024, chunkSize: chunk)
        XCTAssertEqual(total50M, 52_428_965)
        let ranges50M = cipher.expectedPartByteRanges(totalCiphertextSize: total50M, partCount: 5)
        XCTAssertEqual(ranges50M.count, 5)
        XCTAssertEqual(ranges50M.last?.length, Int(chunk + 5 * 33))

        let total200M = expectedCiphertextBytes(plaintextSize: 200 * 1024 * 1024, chunkSize: chunk)
        XCTAssertEqual(total200M, 209_715_860)
        let ranges200M = cipher.expectedPartByteRanges(totalCiphertextSize: total200M, partCount: 20)
        XCTAssertEqual(ranges200M.count, 20)
        XCTAssertEqual(ranges200M.last?.length, Int(chunk + 20 * 33))
    }
}

private final class StreamMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension StreamingSecurityTests {
    func testCompleteRecoversAfterLostResponseWithoutRepeatingUpload() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamMockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); StreamMockURLProtocol.handler = nil }
        let base = "http://127.0.0.1:8181"
        let relay = URLSessionRelayClient(baseURLString: base, session: session)
        await relay.configure(baseURLString: base, identity: IdentityKeyGenerator.generateIdentity(displayName: "Owner"))
        var completions = 0
        StreamMockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let json: String
            switch url.path {
            case "/v1/auth/challenge": json = #"{"challenge_id":"id","nonce":"AQID"}"#
            case "/v1/auth/verify": json = #"{"token":"test","expires_at":4102444800}"#
            case "/v1/media/complete":
                completions += 1
                let data: Data
                if let body = request.httpBody { data = body }
                else {
                    let stream = try XCTUnwrap(request.httpBodyStream)
                    stream.open()
                    defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 1024)
                    let count = stream.read(&bytes, maxLength: 1024)
                    data = Data(bytes.prefix(max(count, 0)))
                }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(body["recover_claim"] as? Bool, completions > 1)
                if completions == 1 { throw URLError(.networkConnectionLost) }
                json = #"{"blob_id":"b","object_key":"tmp/b","completed":true,"claim_token":"new"}"#
            default: throw URLError(.badURL)
            }
            return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)), Data(json.utf8))
        }
        let response = try await relay.completeMediaUpload(blobID: "b", uploadID: "u", parts: [.init(partNumber: 1, etag: "tag")])
        XCTAssertEqual(response.claim_token, "new")
        XCTAssertEqual(completions, 2)
    }
}
