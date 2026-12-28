import CryptoKit
import Foundation

/// 生成双方严格对称的 16 位数字安全指纹（防服务端中间人替换公钥）。
/// 输出格式示例：`4821 · 9034 · 1172 · 8840`
public enum SafetyNumberGenerator {
    public static func fingerprint(localPublicKey: Data, remotePublicKey: Data) -> String {
        let ordered: [Data]
        if localPublicKey.lexicographicallyPrecedes(remotePublicKey) {
            ordered = [localPublicKey, remotePublicKey]
        } else {
            ordered = [remotePublicKey, localPublicKey]
        }

        var digest = Data()
        digest.append(contentsOf: "easychat-safety-number-v1:".utf8)
        digest.append(ordered[0])
        digest.append(0x00)
        digest.append(ordered[1])

        var current = Data(SHA256.hash(data: digest))
        for _ in 0..<512 {
            var hasher = SHA256()
            hasher.update(data: current)
            hasher.update(data: ordered[0])
            hasher.update(data: ordered[1])
            current = Data(hasher.finalize())
        }

        let bytes = Array(current)
        var groups: [String] = []
        groups.reserveCapacity(4)
        for i in 0..<4 {
            let offset = i * 4
            let value =
                (UInt32(bytes[offset]) << 24) |
                (UInt32(bytes[offset + 1]) << 16) |
                (UInt32(bytes[offset + 2]) << 8) |
                UInt32(bytes[offset + 3])
            groups.append(String(format: "%04u", value % 10_000))
        }
        return groups.joined(separator: " · ")
    }
}
