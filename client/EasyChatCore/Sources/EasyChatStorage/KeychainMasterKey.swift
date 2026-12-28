import CryptoKit
import Foundation
import Security

public protocol MasterKeyProvider: Sendable {
    func loadOrCreateMasterKey() throws -> Data
}

public enum KeychainError: LocalizedError, Sendable {
    case unexpectedStatus(OSStatus)
    case invalidKeyData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let hint = status == errSecMissingEntitlement ? "：缺少应用签名或 Keychain 权限" : ""
            return "Keychain 访问失败（OSStatus \(status)\(hint)）"
        case .invalidKeyData:
            return "Keychain 主密钥数据损坏或长度无效"
        }
    }
}

/// 生产级 Keychain 256-bit 主密钥存储器（仅限本机解锁后访问，不参与 iCloud 备份）。
public struct KeychainMasterKeyProvider: MasterKeyProvider {
    private let service: String
    private let account: String

    public init(service: String = "com.easychat.localvault", account: String = "master-key-v1") {
        self.service = service
        self.account = account
    }

    public func loadOrCreateMasterKey() throws -> Data {
        if let existing = try readKey() {
            return existing
        }
        let generated = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try saveKey(generated)
        return generated
    }

    private func readKey() throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, data.count == 32 else {
            throw KeychainError.invalidKeyData
        }
        return data
    }

    private func saveKey(_ data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// 单元测试用内存主密钥提供器。
public final class InMemoryMasterKeyProvider: MasterKeyProvider, @unchecked Sendable {
    private let key: Data

    public init(key: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) {
        self.key = key
    }

    public func loadOrCreateMasterKey() throws -> Data {
        key
    }
}
