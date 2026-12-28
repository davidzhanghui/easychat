import CryptoKit
import Foundation
import Security

/// TLS 证书固定（Certificate Pinning）代理：
/// 针对无域名自签名 HTTPS/WSS 中转节点，通过对比服务端叶子证书 DER 的 SHA-256 指纹，
/// 彻底防御中间人攻击、伪造证书及明文嗅探。仅用于 VPS 连接，绝不应用于 Cloudflare R2 预签名 URL。
public final class PinnedTLSSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    public let normalizedPinHex: String
    private let lock = NSLock()
    private var _lastRejectionReason: String?

    public var lastRejectionReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastRejectionReason
    }

    public func clearRejectionReason() {
        lock.lock()
        _lastRejectionReason = nil
        lock.unlock()
    }

    private func setRejectionReason(_ reason: String?) {
        lock.lock()
        _lastRejectionReason = reason
        lock.unlock()
    }

    public init(pinnedCertSHA256: String) {
        self.normalizedPinHex = Self.normalizeHex(pinnedCertSHA256)
        super.init()
    }

    public static func normalizeHex(_ raw: String) -> String {
        raw.lowercased().filter { !$0.isWhitespace && $0 != ":" }
    }

    /// 常量时间比对证书 DER 字节的 SHA-256 摘要与期望的十六进制指纹。
    public static func matchesPin(certificateDER: Data, expectedSHA256Hex: String) -> Bool {
        let normalized = normalizeHex(expectedSHA256Hex)
        guard normalized.count == 64 else { return false }
        let digestHex = SHA256.hash(data: certificateDER)
            .map { String(format: "%02x", $0) }
            .joined()
        return constantTimeEqual(digestHex, normalized)
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard normalizedPinHex.count == 64 else {
            setRejectionReason("SHA-256 指纹应为 64 位十六进制（当前 \(normalizedPinHex.count) 位）")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leafCert = chain.first else {
            setRejectionReason("未能读取服务端 TLS 证书链")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let derData = SecCertificateCopyData(leafCert) as Data
        if Self.matchesPin(certificateDER: derData, expectedSHA256Hex: normalizedPinHex) {
            setRejectionReason(nil)
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            setRejectionReason("服务端证书 SHA-256 指纹不匹配（请核对 .tls_sha256.txt）")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
