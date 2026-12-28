import CryptoKit
import EasyChatDomain
import Foundation

public enum ChunkedCipherError: Error, Sendable, Equatable {
    case emptyBlobID
    case invalidKeySize
    case invalidChunkSequence(expected: Int, actual: Int)
    case missingFinalChunk
    case unexpectedTrailingChunk
    case authenticationFailed
    case sizeLimitExceeded
    case fileIOFailed
}

public struct EncryptedChunk: Sendable, Equatable {
    public let index: Int
    public let isFinal: Bool
    public let combined: Data

    public init(index: Int, isFinal: Bool, combined: Data) {
        self.index = index
        self.isFinal = isFinal
        self.combined = combined
    }
}

public struct StreamingEncryptResult: Sendable, Equatable {
    public let plaintextSize: Int64
    public let ciphertextSize: Int64
    public let sha256: Data
    public let chunkCount: Int

    public init(plaintextSize: Int64, ciphertextSize: Int64, sha256: Data, chunkCount: Int) {
        self.plaintextSize = plaintextSize
        self.ciphertextSize = ciphertextSize
        self.sha256 = sha256
        self.chunkCount = chunkCount
    }
}

public struct StreamingDecryptResult: Sendable, Equatable {
    public let plaintextSize: Int64
    public let sha256: Data

    public init(plaintextSize: Int64, sha256: Data) {
        self.plaintextSize = plaintextSize
        self.sha256 = sha256
    }
}

public struct StreamByteRange: Sendable, Equatable {
    public let partNumber: Int
    public let offset: UInt64
    public let length: Int

    public init(partNumber: Int, offset: UInt64, length: Int) {
        self.partNumber = partNumber
        self.offset = offset
        self.length = length
    }
}

/// 流式分片 AES-256-GCM 加解密器。
/// 每个切片使用独立派生 nonce，并将 `blobID | chunkIndex | isFinal` 绑定至 AAD，
/// 严格防御密文篡改、切片重排、末尾截断与跨文件替换。
public struct ChunkedFileCipher: Sendable {
    public let chunkSize: Int

    public init(chunkSize: Int = Int(EasyChatLimits.chunkSizeBytes)) {
        self.chunkSize = max(1, chunkSize)
    }

    public static func generateFileKey() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    /// 按当前密文流协议计算每个 R2 分片在密文临时文件中的字节偏移与长度。
    public func expectedPartByteRanges(totalCiphertextSize: Int64, partCount: Int) -> [StreamByteRange] {
        guard totalCiphertextSize > 0, partCount > 0 else { return [] }
        if partCount == 1 {
            return [StreamByteRange(partNumber: 1, offset: 0, length: Int(totalCiphertextSize))]
        }
        var ranges: [StreamByteRange] = []
        ranges.reserveCapacity(partCount)
        let chunk64 = Int64(chunkSize)
        for i in 0..<partCount {
            let start = Int64(i) * chunk64
            guard start < totalCiphertextSize else { break }
            let end: Int64 = (i == partCount - 1) ? totalCiphertextSize : min(start + chunk64, totalCiphertextSize)
            ranges.append(StreamByteRange(partNumber: i + 1, offset: UInt64(start), length: Int(end - start)))
        }
        return ranges
    }

    /// 基于文件句柄的流式分片加密：内存峰值有界为单个分片（10 MiB），同步增量计算明文 SHA-256。
    public func encryptFile(at inputURL: URL, to outputURL: URL, fileKey: Data, blobID: String) throws -> StreamingEncryptResult {
        guard !blobID.isEmpty else { throw ChunkedCipherError.emptyBlobID }
        guard fileKey.count == 32 else { throw ChunkedCipherError.invalidKeySize }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }
        guard fm.createFile(atPath: outputURL.path, contents: nil) else {
            throw ChunkedCipherError.fileIOFailed
        }

        do {
            let inHandle = try FileHandle(forReadingFrom: inputURL)
            defer { try? inHandle.close() }
            let outHandle = try FileHandle(forWritingTo: outputURL)
            defer { try? outHandle.close() }

            let key = SymmetricKey(data: fileKey)
            var hasher = SHA256()
            var totalPlain: Int64 = 0
            var totalCipher: Int64 = 0
            var index = 0

            let currentData = try Self.readExact(from: inHandle, maxBytes: chunkSize)
            if currentData.isEmpty {
                let chunk = try sealChunk(Data(), key: key, blobID: blobID, index: 0, isFinal: true)
                let header = Self.encodeChunkHeader(combinedCount: chunk.combined.count, isFinal: true)
                try outHandle.write(contentsOf: header)
                try outHandle.write(contentsOf: chunk.combined)
                let digest = Data(hasher.finalize())
                return StreamingEncryptResult(
                    plaintextSize: 0,
                    ciphertextSize: Int64(header.count + chunk.combined.count),
                    sha256: digest,
                    chunkCount: 1
                )
            }

            var buffered = currentData
            while true {
                let next = try Self.readExact(from: inHandle, maxBytes: chunkSize)
                let isFinal = next.isEmpty
                let plainSlice = buffered
                let currentIndex = index
                try autoreleasepool {
                    hasher.update(data: plainSlice)
                    totalPlain += Int64(plainSlice.count)
                    let chunk = try sealChunk(plainSlice, key: key, blobID: blobID, index: currentIndex, isFinal: isFinal)
                    let header = Self.encodeChunkHeader(combinedCount: chunk.combined.count, isFinal: isFinal)
                    try outHandle.write(contentsOf: header)
                    try outHandle.write(contentsOf: chunk.combined)
                    totalCipher += Int64(header.count + chunk.combined.count)
                }
                index += 1
                if isFinal {
                    break
                }
                buffered = next
            }

            let digest = Data(hasher.finalize())
            return StreamingEncryptResult(
                plaintextSize: totalPlain,
                ciphertextSize: totalCipher,
                sha256: digest,
                chunkCount: index
            )
        } catch let err as ChunkedCipherError {
            try? fm.removeItem(at: outputURL)
            throw err
        } catch {
            try? fm.removeItem(at: outputURL)
            throw error
        }
    }

    /// 基于文件句柄的流式校验与解密：逐块验证长度、顺序、isFinal、无尾部残留与明文 SHA-256。
    public func decryptFile(
        at inputURL: URL,
        to outputURL: URL,
        fileKey: Data,
        blobID: String,
        expectedSHA256: Data? = nil,
        maxPlaintextBytes: Int64? = nil
    ) throws -> StreamingDecryptResult {
        guard !blobID.isEmpty else { throw ChunkedCipherError.emptyBlobID }
        guard fileKey.count == 32 else { throw ChunkedCipherError.invalidKeySize }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }
        guard fm.createFile(atPath: outputURL.path, contents: nil) else {
            throw ChunkedCipherError.fileIOFailed
        }

        do {
            let inHandle = try FileHandle(forReadingFrom: inputURL)
            defer { try? inHandle.close() }
            let outHandle = try FileHandle(forWritingTo: outputURL)
            defer { try? outHandle.close() }

            let key = SymmetricKey(data: fileKey)
            var hasher = SHA256()
            var totalPlain: Int64 = 0
            var index = 0
            var sawFinal = false
            // 单个 AES-GCM 密文块最大长度 = chunkSize + 12B nonce + 16B tag
            let maxCombinedLen = chunkSize + 28

            while true {
                let header = try Self.readExact(from: inHandle, maxBytes: 5)
                if header.isEmpty {
                    break
                }
                if sawFinal {
                    throw ChunkedCipherError.unexpectedTrailingChunk
                }
                guard header.count == 5 else {
                    throw ChunkedCipherError.authenticationFailed
                }
                let len = Self.readUInt32BE(header, offset: 0)
                let isFinalByte = header[header.startIndex + 4]
                guard (isFinalByte == 0 || isFinalByte == 1), len >= 28, len <= maxCombinedLen else {
                    throw ChunkedCipherError.authenticationFailed
                }
                let combined = try Self.readExact(from: inHandle, maxBytes: len)
                guard combined.count == len else {
                    throw ChunkedCipherError.authenticationFailed
                }
                let isFinal = (isFinalByte == 1)
                let chunkIndex = index
                try autoreleasepool {
                    let chunk = EncryptedChunk(index: chunkIndex, isFinal: isFinal, combined: combined)
                    let plaintext = try openChunk(chunk, key: key, blobID: blobID)
                    if let limit = maxPlaintextBytes, totalPlain + Int64(plaintext.count) > limit {
                        throw ChunkedCipherError.sizeLimitExceeded
                    }
                    hasher.update(data: plaintext)
                    try outHandle.write(contentsOf: plaintext)
                    totalPlain += Int64(plaintext.count)
                }
                if isFinal {
                    sawFinal = true
                }
                index += 1
            }

            guard sawFinal else {
                throw ChunkedCipherError.missingFinalChunk
            }
            let digest = Data(hasher.finalize())
            if let expectedSHA256, digest != expectedSHA256 {
                throw ChunkedCipherError.authenticationFailed
            }
            return StreamingDecryptResult(plaintextSize: totalPlain, sha256: digest)
        } catch let err as ChunkedCipherError {
            try? fm.removeItem(at: outputURL)
            throw err
        } catch {
            try? fm.removeItem(at: outputURL)
            throw error
        }
    }

    public func encrypt(data plaintext: Data, fileKey: Data, blobID: String) throws -> [EncryptedChunk] {
        guard !blobID.isEmpty else { throw ChunkedCipherError.emptyBlobID }
        guard fileKey.count == 32 else { throw ChunkedCipherError.invalidKeySize }

        let key = SymmetricKey(data: fileKey)
        if plaintext.isEmpty {
            let chunk = try sealChunk(Data(), key: key, blobID: blobID, index: 0, isFinal: true)
            return [chunk]
        }

        let totalBytes = plaintext.count
        let totalChunks = (totalBytes + chunkSize - 1) / chunkSize
        var result: [EncryptedChunk] = []
        result.reserveCapacity(totalChunks)

        for index in 0..<totalChunks {
            let start = plaintext.index(plaintext.startIndex, offsetBy: index * chunkSize)
            let endOffset = min((index + 1) * chunkSize, totalBytes)
            let end = plaintext.index(plaintext.startIndex, offsetBy: endOffset)
            let slice = Data(plaintext[start..<end])
            let isFinal = (index == totalChunks - 1)
            result.append(try sealChunk(slice, key: key, blobID: blobID, index: index, isFinal: isFinal))
        }
        return result
    }

    public func decrypt(chunks: [EncryptedChunk], fileKey: Data, blobID: String) throws -> Data {
        guard !blobID.isEmpty else { throw ChunkedCipherError.emptyBlobID }
        guard fileKey.count == 32 else { throw ChunkedCipherError.invalidKeySize }
        guard !chunks.isEmpty else { throw ChunkedCipherError.missingFinalChunk }

        let key = SymmetricKey(data: fileKey)
        var output = Data()
        var sawFinal = false

        for (expectedIndex, chunk) in chunks.enumerated() {
            if sawFinal {
                throw ChunkedCipherError.unexpectedTrailingChunk
            }
            guard chunk.index == expectedIndex else {
                throw ChunkedCipherError.invalidChunkSequence(expected: expectedIndex, actual: chunk.index)
            }
            let plaintext = try openChunk(chunk, key: key, blobID: blobID)
            output.append(plaintext)
            if chunk.isFinal {
                sawFinal = true
            }
        }

        guard sawFinal else {
            throw ChunkedCipherError.missingFinalChunk
        }
        return output
    }

    /// 将切片序列打包为长度前缀字节流，便于通过单一对象存储 Key 精确还原每片边界与 `isFinal` 标志。
    /// 每片格式：`[4B big-endian combined length][1B isFinal (0|1)][combined bytes]`
    public func encodeStream(_ chunks: [EncryptedChunk]) -> Data {
        var out = Data()
        for chunk in chunks {
            out.append(Self.encodeChunkHeader(combinedCount: chunk.combined.count, isFinal: chunk.isFinal))
            out.append(chunk.combined)
        }
        return out
    }

    /// 从长度前缀字节流逆向拆解密文切片，直接按 Data 切片读取（避免整块 Array<UInt8> 拷贝）。
    public func decodeStream(_ data: Data) throws -> [EncryptedChunk] {
        var chunks: [EncryptedChunk] = []
        var offset = 0
        var index = 0
        let total = data.count
        let start = data.startIndex
        let maxCombinedLen = chunkSize + 28

        while offset < total {
            guard offset + 5 <= total else {
                throw ChunkedCipherError.authenticationFailed
            }
            let headerStart = start + offset
            let len =
                (Int(data[headerStart]) << 24) |
                (Int(data[headerStart + 1]) << 16) |
                (Int(data[headerStart + 2]) << 8) |
                Int(data[headerStart + 3])
            let isFinalByte = data[headerStart + 4]
            guard isFinalByte == 0 || isFinalByte == 1, len >= 0, len <= maxCombinedLen else {
                throw ChunkedCipherError.authenticationFailed
            }
            offset += 5
            guard offset + len <= total else {
                throw ChunkedCipherError.authenticationFailed
            }
            let payloadStart = start + offset
            let combined = data.subdata(in: payloadStart..<(payloadStart + len))
            offset += len
            chunks.append(EncryptedChunk(index: index, isFinal: isFinalByte == 1, combined: combined))
            index += 1
        }
        guard !chunks.isEmpty else {
            throw ChunkedCipherError.missingFinalChunk
        }
        return chunks
    }

    /// 将 `encodeStream(_:)` 生成的字节流按 R2 Multipart 分片数无损切分。
    public func sliceEncodedStream(_ streamData: Data, partCount: Int) -> [Data] {
        guard partCount > 1 else {
            return [streamData]
        }
        var slices: [Data] = []
        slices.reserveCapacity(partCount)
        let total = streamData.count
        for i in 0..<partCount {
            let startOffset = i * chunkSize
            guard startOffset < total else {
                break
            }
            let endOffset: Int
            if i == partCount - 1 {
                endOffset = total
            } else {
                endOffset = min((i + 1) * chunkSize, total)
            }
            let start = streamData.index(streamData.startIndex, offsetBy: startOffset)
            let end = streamData.index(streamData.startIndex, offsetBy: endOffset)
            slices.append(Data(streamData[start..<end]))
        }
        return slices
    }

    private func sealChunk(_ data: Data, key: SymmetricKey, blobID: String, index: Int, isFinal: Bool) throws -> EncryptedChunk {
        let nonce = try deriveNonce(key: key, blobID: blobID, index: index)
        let aad = makeAAD(blobID: blobID, index: index, isFinal: isFinal)
        let sealed = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: aad)
        guard let combined = sealed.combined else {
            throw ChunkedCipherError.authenticationFailed
        }
        return EncryptedChunk(index: index, isFinal: isFinal, combined: combined)
    }

    private func openChunk(_ chunk: EncryptedChunk, key: SymmetricKey, blobID: String) throws -> Data {
        let aad = makeAAD(blobID: blobID, index: chunk.index, isFinal: chunk.isFinal)
        do {
            let box = try AES.GCM.SealedBox(combined: chunk.combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw ChunkedCipherError.authenticationFailed
        }
    }

    private func deriveNonce(key: SymmetricKey, blobID: String, index: Int) throws -> AES.GCM.Nonce {
        var info = Data("easychat-chunk-nonce-v1|\(blobID)|\(index)".utf8)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            info: info,
            outputByteCount: 12
        )
        info.removeAll()
        let nonceData = derived.withUnsafeBytes { Data($0) }
        return try AES.GCM.Nonce(data: nonceData)
    }

    private func makeAAD(blobID: String, index: Int, isFinal: Bool) -> Data {
        Data("easychat-chunk-aad-v1|\(blobID)|\(index)|\(isFinal ? 1 : 0)".utf8)
    }

    private static func encodeChunkHeader(combinedCount: Int, isFinal: Bool) -> Data {
        var header = Data(capacity: 5)
        var len = UInt32(combinedCount).bigEndian
        withUnsafeBytes(of: &len) { header.append(contentsOf: $0) }
        header.append(isFinal ? 1 : 0)
        return header
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> Int {
        let i = data.startIndex + offset
        return (Int(data[i]) << 24) |
            (Int(data[i + 1]) << 16) |
            (Int(data[i + 2]) << 8) |
            Int(data[i + 3])
    }

    private static func readExact(from handle: FileHandle, maxBytes: Int) throws -> Data {
        var collected = Data()
        while collected.count < maxBytes {
            guard let chunk = try handle.read(upToCount: maxBytes - collected.count), !chunk.isEmpty else {
                break
            }
            collected.append(chunk)
        }
        return collected
    }
}
