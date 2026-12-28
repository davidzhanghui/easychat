import CryptoKit
import EasyChatDomain
import Foundation

public enum PairHandshakeError: Error, Sendable, Equatable {
    case invalidCiphertext
    case decryptionFailed
    case invalidSignature
    case mailboxMismatch
}

private struct SignedPairHandshake: Codable, Sendable {
    let payload: PairingPayload
    let signature: Data
}

/// 单向扫码/输码后的自动双向配对加密回执协议：
/// - 设备 B 领取 A 的连接码后，已掌握 A 的 X25519 公钥与一次性投递令牌；
/// - B 生成自己的 `deliveryToken_B`，用 Ed25519 对本机名片签名，再以临时 X25519 + HKDF-SHA256 + AES-256-GCM 加密发送给 A；
/// - A 解密并校验签名及 `mailboxID` 一致性后，自动保存 B 并签收销毁服务端密文，实现零服务端改造的双向配对。
public enum PairHandshakeCipher {
    private static let protocolSalt = Data("easychat-pair-handshake-v1".utf8)

    public static func seal(
        senderSecrets: LocalIdentitySecrets,
        recipientMailboxID: String,
        recipientKeyAgreementPublicKey: Data,
        senderDeliveryToken: String
    ) throws -> Data {
        let payload = PairingPayload(
            mailboxID: senderSecrets.identity.mailboxID,
            displayName: senderSecrets.identity.displayName,
            ed25519PublicKey: senderSecrets.identity.identityPublicKey,
            keyAgreementPublicKey: senderSecrets.keyAgreementPublicKey,
            deliveryToken: senderDeliveryToken
        )
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: senderSecrets.ed25519PrivateKey)
        let signature = try signingKey.signature(for: canonicalMessage(for: payload))
        let envelope = SignedPairHandshake(payload: payload, signature: signature)
        let plaintext = try JSONEncoder().encode(envelope)

        let ephPriv = Curve25519.KeyAgreement.PrivateKey()
        let recipientPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientKeyAgreementPublicKey)
        let shared = try ephPriv.sharedSecretFromKeyAgreement(with: recipientPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: protocolSalt,
            sharedInfo: Data("\(payload.mailboxID)->\(recipientMailboxID)".utf8),
            outputByteCount: 32
        )
        let aad = Data("easychat-pair-handshake-v1|\(payload.mailboxID)|\(recipientMailboxID)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: symKey, authenticating: aad)
        guard let combined = sealed.combined else {
            throw PairHandshakeError.decryptionFailed
        }
        return ephPriv.publicKey.rawRepresentation + combined
    }

    public static func open(
        ciphertext: Data,
        expectedSenderMailboxID: String,
        recipientSecrets: LocalIdentitySecrets
    ) throws -> PairingPayload {
        guard ciphertext.count > 32 + 28 else {
            throw PairHandshakeError.invalidCiphertext
        }
        let ephPubRaw = Data(ciphertext.prefix(32))
        let combined = Data(ciphertext.dropFirst(32))

        let ephPub: Curve25519.KeyAgreement.PublicKey
        let recipientPriv: Curve25519.KeyAgreement.PrivateKey
        do {
            ephPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephPubRaw)
            recipientPriv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: recipientSecrets.keyAgreementPrivateKey)
        } catch {
            throw PairHandshakeError.invalidCiphertext
        }

        let shared = try recipientPriv.sharedSecretFromKeyAgreement(with: ephPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: protocolSalt,
            sharedInfo: Data("\(expectedSenderMailboxID)->\(recipientSecrets.identity.mailboxID)".utf8),
            outputByteCount: 32
        )
        let aad = Data("easychat-pair-handshake-v1|\(expectedSenderMailboxID)|\(recipientSecrets.identity.mailboxID)".utf8)

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: symKey, authenticating: aad)
        } catch {
            throw PairHandshakeError.decryptionFailed
        }

        guard let signed = try? JSONDecoder().decode(SignedPairHandshake.self, from: plaintext) else {
            throw PairHandshakeError.decryptionFailed
        }

        let payload = signed.payload
        let derivedMailbox = IdentityKeyGenerator.mailboxID(fromEd25519PublicKey: payload.ed25519PublicKey)
        guard derivedMailbox == payload.mailboxID, payload.mailboxID == expectedSenderMailboxID else {
            throw PairHandshakeError.mailboxMismatch
        }

        guard let verifyKey = try? Curve25519.Signing.PublicKey(rawRepresentation: payload.ed25519PublicKey),
              verifyKey.isValidSignature(signed.signature, for: canonicalMessage(for: payload)) else {
            throw PairHandshakeError.invalidSignature
        }
        return payload
    }

    private static func canonicalMessage(for payload: PairingPayload) -> Data {
        var msg = Data()
        msg.append(payload.ed25519PublicKey)
        msg.append(payload.keyAgreementPublicKey)
        msg.append(Data("|\(payload.mailboxID)|\(payload.deliveryToken)|\(payload.displayName)".utf8))
        return msg
    }
}
