import CryptoKit
import Foundation

/// 局域网近场换机迁移加密辅助（配对码 `MIG-XXXX` + X25519 临时会话密钥 + AES-256-GCM）。
public enum NearbyPairingCipher {
    public static func generatePairingCode() -> String {
        let bytes = SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) }
        let value = (Int(bytes[0]) << 8 | Int(bytes[1])) % 10_000
        return String(format: "MIG-%04d", value)
    }

    public static func sealMigrationPayload(
        _ payload: Data,
        pairingCode: String,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        let key = try deriveKey(pairingCode: pairingCode, localPrivateKey: localPrivateKey, remotePublicKey: remotePublicKey)
        let aad = Data("easychat-nearby-mig-v1|\(pairingCode)".utf8)
        let sealed = try AES.GCM.seal(payload, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw ChunkedCipherError.authenticationFailed
        }
        return combined
    }

    public static func openMigrationPayload(
        _ combined: Data,
        pairingCode: String,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        let key = try deriveKey(pairingCode: pairingCode, localPrivateKey: localPrivateKey, remotePublicKey: remotePublicKey)
        let aad = Data("easychat-nearby-mig-v1|\(pairingCode)".utf8)
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    private static func deriveKey(
        pairingCode: String,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> SymmetricKey {
        let secret = try localPrivateKey.sharedSecretFromKeyAgreement(with: remotePublicKey)
        return secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("easychat-mig-salt|\(pairingCode)".utf8),
            sharedInfo: Data("migration-session-key".utf8),
            outputByteCount: 32
        )
    }
}
