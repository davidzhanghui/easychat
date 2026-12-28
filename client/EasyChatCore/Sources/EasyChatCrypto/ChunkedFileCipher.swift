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
            var len = UInt32(chunk.combined.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(chunk.isFinal ? 1 : 0)
            out.append(chunk.combined)
        }
        return out
    }

    /// 从长度前缀字节流逆向拆解密文切片，校验长度与末尾完整度。
    public func decodeStream(_ data: Data) throws -> [EncryptedChunk] {
        var chunks: [EncryptedChunk] = []
        var offset = 0
        var index = 0
        let bytes = Array(data)

        while offset < bytes.count {
            guard offset + 5 <= bytes.count else {
                throw ChunkedCipherError.authenticationFailed
            }
            let len =
                (Int(bytes[offset]) << 24) |
                (Int(bytes[offset + 1]) << 16) |
                (Int(bytes[offset + 2]) << 8) |
                Int(bytes[offset + 3])
            let isFinalByte = bytes[offset + 4]
            guard isFinalByte == 0 || isFinalByte == 1, len >= 0 else {
                throw ChunkedCipherError.authenticationFailed
            }
            offset += 5
            guard offset + len <= bytes.count else {
                throw ChunkedCipherError.authenticationFailed
            }
            let combined = Data(bytes[offset..<(offset + len)])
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
    /// - `partCount <= 1` 时直接返回整段字节流；
    /// - `partCount > 1` 时前 `partCount - 1` 片各取 `chunkSize`（满足 S3/R2 非末片 >= 5 MiB），
    ///   最后一片吸收剩余全部字节（含每片 33 字节 header/nonce/GCM tag 开销），避免末尾截断。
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
}
