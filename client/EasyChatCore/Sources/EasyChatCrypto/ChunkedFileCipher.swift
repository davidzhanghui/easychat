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
