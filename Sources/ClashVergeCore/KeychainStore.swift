import Foundation
import Security

public struct KeychainReadResult: Equatable, Sendable {
    public let status: OSStatus
    public let password: String?

    public init(status: OSStatus, password: String?) {
        self.status = status
        self.password = password
    }

    public var isNotFound: Bool { status == errSecItemNotFound }
    public var isSuccess: Bool { status == errSecSuccess || status == errSecItemNotFound }
}

public enum KeychainError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus, operation: String)

    public var status: OSStatus? {
        switch self {
        case .unexpectedStatus(let status, _): return status
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status, let operation):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(operation) failed: \(message) (\(status))"
        }
    }
}

/// Thin wrapper around the login keychain for WebDAV credentials.
///
/// Uses the classic macOS file-based login keychain, which works for both ad-hoc and
/// signed builds without requiring keychain-access-groups entitlements. Per `SecItem.h`,
/// `kSecAttrAccessible` is only honored on macOS for synchronizable items or when
/// `kSecUseDataProtectionKeychain` is set, so it is intentionally omitted here.
public enum KeychainStore {
    public static let webDAVService = "io.github.clash-verge-rev.clash-verge-rev.webdav"
    public static let webDAVAccount = "password"

    private static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public static func readPasswordResult(
        service: String = webDAVService,
        account: String = webDAVAccount
    ) -> KeychainReadResult {
        var request = query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        guard status == errSecSuccess else {
            return KeychainReadResult(status: status, password: nil)
        }
        guard let data = item as? Data else {
            return KeychainReadResult(status: errSecDecode, password: nil)
        }
        guard let password = String(data: data, encoding: .utf8) else {
            return KeychainReadResult(status: errSecDecode, password: nil)
        }
        return KeychainReadResult(status: errSecSuccess, password: password)
    }

    /// Returns the stored password, or an empty string when missing or unreadable.
    /// Call `readPasswordResult` when the difference between "not found" and a keychain
    /// error needs to be surfaced to the user.
    public static func readPassword(service: String = webDAVService, account: String = webDAVAccount) -> String {
        readPasswordResult(service: service, account: account).password ?? ""
    }

    public static func savePasswordResult(
        _ password: String,
        service: String = webDAVService,
        account: String = webDAVAccount
    ) -> Result<Void, KeychainError> {
        guard !password.isEmpty else {
            return deletePasswordResult(service: service, account: account)
        }
        let data = Data(password.utf8)
        let base = query(service: service, account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]

        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return .success(()) }
        guard updateStatus == errSecItemNotFound else {
            return .failure(.unexpectedStatus(updateStatus, operation: "update"))
        }

        var addQuery = base
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return .success(()) }
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
            if retryStatus == errSecSuccess { return .success(()) }
            return .failure(.unexpectedStatus(retryStatus, operation: "update"))
        }
        return .failure(.unexpectedStatus(addStatus, operation: "add"))
    }

    @discardableResult
    public static func savePassword(_ password: String, service: String = webDAVService, account: String = webDAVAccount) -> Bool {
        switch savePasswordResult(password, service: service, account: account) {
        case .success:
            return true
        case .failure:
            return false
        }
    }

    public static func deletePasswordResult(
        service: String = webDAVService,
        account: String = webDAVAccount
    ) -> Result<Void, KeychainError> {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return .success(())
        }
        return .failure(.unexpectedStatus(status, operation: "delete"))
    }

    @discardableResult
    public static func deletePassword(service: String = webDAVService, account: String = webDAVAccount) -> Bool {
        switch deletePasswordResult(service: service, account: account) {
        case .success:
            return true
        case .failure:
            return false
        }
    }
}
