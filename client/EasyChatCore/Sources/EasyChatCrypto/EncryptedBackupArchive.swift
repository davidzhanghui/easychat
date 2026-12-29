import CryptoKit
import EasyChatDomain
import Foundation

public enum BackupArchiveError: Error, Sendable, Equatable {
    case invalidPassphrase
    case corruptedArchive
    case unsupportedVersion(Int)
}

/// `.ecbk` 单文件口令加密备份包（16B 随机盐 + 高迭代 HMAC-SHA256 KDF + AES-256-GCM）。
public enum EncryptedBackupArchive {
    private static let magic = Data("ECBK1".utf8)
    private static let saltLength = 16
    private static let kdfIterations = 12_000

    public static func seal(_ payload: BackupArchivePayload, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else {
            throw BackupArchiveError.invalidPassphrase
        }
        let saltKey = SymmetricKey(size: .bits128)
        let salt = saltKey.withUnsafeBytes { Data($0) }
        let derivedKey = deriveKey(passphrase: passphrase, salt: salt)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(payload)

        let aad = magic + salt
        let sealed = try AES.GCM.seal(plaintext, using: derivedKey, authenticating: aad)
        guard let combined = sealed.combined else {
            throw BackupArchiveError.corruptedArchive
        }

        var archive = Data()
        archive.append(magic)
        archive.append(salt)
        archive.append(combined)
        return archive
    }

    public static func open(_ archiveData: Data, passphrase: String) throws -> BackupArchivePayload {
        guard !passphrase.isEmpty else {
            throw BackupArchiveError.invalidPassphrase
        }
        let headerSize = magic.count + saltLength
        guard archiveData.count > headerSize else {
            throw BackupArchiveError.corruptedArchive
        }
        guard archiveData.prefix(magic.count) == magic else {
            throw BackupArchiveError.corruptedArchive
        }

        let saltStart = archiveData.index(archiveData.startIndex, offsetBy: magic.count)
        let saltEnd = archiveData.index(saltStart, offsetBy: saltLength)
        let salt = Data(archiveData[saltStart..<saltEnd])
        let combined = Data(archiveData[saltEnd...])

        let derivedKey = deriveKey(passphrase: passphrase, salt: salt)
        let aad = magic + salt

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: derivedKey, authenticating: aad)
        } catch {
            throw BackupArchiveError.invalidPassphrase
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload: BackupArchivePayload
        do {
            payload = try decoder.decode(BackupArchivePayload.self, from: plaintext)
        } catch {
            throw BackupArchiveError.corruptedArchive
        }
        guard BackupArchivePayload.supportedSchemaVersions.contains(payload.schemaVersion) else {
            throw BackupArchiveError.unsupportedVersion(payload.schemaVersion)
        }
        return payload
    }

    private static func deriveKey(passphrase: String, salt: Data) -> SymmetricKey {
        let passKey = SymmetricKey(data: Data(passphrase.utf8))
        var state = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0x00, 0x00, 0x00, 0x01]), using: passKey))
        var accumulated = state
        for _ in 1..<kdfIterations {
            state = Data(HMAC<SHA256>.authenticationCode(for: state, using: passKey))
            let count = min(accumulated.count, state.count)
            for idx in 0..<count {
                accumulated[idx] ^= state[idx]
            }
        }
        return SymmetricKey(data: accumulated)
    }
}
