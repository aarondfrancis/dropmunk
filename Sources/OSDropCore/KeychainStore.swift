import Foundation
import Security

public protocol SecretStore: Sendable {
    func saveSecret(_ secret: String, account: String) throws
    func readSecret(account: String) throws -> String?
    func deleteSecret(account: String) throws
}

public enum KeychainError: LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))"
        }
    }
}

/// Stores Dropmunk secrets in the macOS login keychain (`kSecClassGenericPassword`).
///
/// Note: Legacy file-based login keychain items do not use `kSecAttrAccessible` (which Apple
/// restricts to Data Protection / iCloud keychain queries); access control is governed by the
/// signed app's designated requirement and macOS login keychain lock state.
public final class KeychainSecretStore: SecretStore {
    /// The Security calls, replaceable so tests never touch a real keychain.
    struct Calls: Sendable {
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        var copy: @Sendable (CFDictionary) -> (OSStatus, CFTypeRef?) = { query in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query, &item)
            return (status, item)
        }
        var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    }

    private let service: String
    private let calls: Calls

    public convenience init(service: String = "com.aarondfrancis.osdrop") {
        self.init(service: service, calls: Calls())
    }

    init(service: String, calls: Calls) {
        self.service = service
        self.calls = calls
    }

    public func saveSecret(_ secret: String, account: String) throws {
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let status = calls.update(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = calls.add(addQuery as CFDictionary)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if status != errSecSuccess {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func readSecret(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (status, item) = calls.copy(query as CFDictionary)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        // See deleteSecret. An erased item counts as deleted.
        if let data = item as? Data, data.isEmpty { return nil }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.unexpectedStatus(errSecDecode)
        }
        return value
    }

    public func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        var status = calls.delete(query as CFDictionary)
        if status == errSecInvalidOwnerEdit {
            // macOS only lets the app delete an item from the path that saved it, so this fails
            // once the app is renamed or moved. It can still update the item. Erase the secret.
            status = calls.update(query as CFDictionary, [kSecValueData as String: Data()] as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    public func saveSecret(_ secret: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = secret
    }

    public func readSecret(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func deleteSecret(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}
