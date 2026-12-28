import CryptoKit
import EasyChatDomain
import Foundation

/// 生成本机 Ed25519（鉴权 + 信箱 ID）与 X25519（密钥协商/棘轮）双密钥对。
public enum IdentityKeyGenerator {
    public static func generateIdentity(displayName: String, now: Date = Date()) -> LocalIdentitySecrets {
        let edPriv = Curve25519.Signing.PrivateKey()
        let edPubData = edPriv.publicKey.rawRepresentation
        let kaPriv = Curve25519.KeyAgreement.PrivateKey()
        let kaPubData = kaPriv.publicKey.rawRepresentation

        let mailboxID = mailboxID(fromEd25519PublicKey: edPubData)
        let identity = LocalIdentity(
            mailboxID: mailboxID,
            displayName: displayName,
            identityPublicKey: edPubData,
            createdAt: now
        )
        return LocalIdentitySecrets(
            identity: identity,
            ed25519PrivateKey: edPriv.rawRepresentation,
            keyAgreementPrivateKey: kaPriv.rawRepresentation,
            keyAgreementPublicKey: kaPubData
        )
    }

    /// 与服务端 `auth.MailboxIDFromPublicKey` 严格一致：SHA-256 前 16 字节小写十六进制。
    public static func mailboxID(fromEd25519PublicKey publicKey: Data) -> String {
        let hash = SHA256.hash(data: publicKey)
        return hash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 使用本机 Ed25519 私钥签名服务端下发的一次性 Challenge nonce。
    public static func signChallenge(nonce: Data, privateKeyRaw: Data) throws -> Data {
        let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyRaw)
        return try priv.signature(for: nonce)
    }

    /// 生成联系人级随机投递凭证（>= 32 字节 Base64URL）。
    public static func generateDeliveryToken() -> String {
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        return bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
