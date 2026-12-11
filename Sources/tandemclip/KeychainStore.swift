import Foundation
import Security

/// Minimal login-Keychain store for the pairing secret. Generic-password items
/// under the app's service; created and read by the app itself, so no prompt.
enum KeychainStore {
    private static let service = "com.tandemclip"

#if DEBUG
    /// Under XCTest every item lives in memory. The installed app's items belong
    /// to a differently signed binary, so reading them from a test run raises an
    /// ACL prompt (or fails), and writing them could replace the real pairing
    /// code or signing key. Compiled out of release builds.
    nonisolated(unsafe) static var testStore: InMemoryKeychain? =
        NSClassFromString("XCTestCase") != nil ? InMemoryKeychain() : nil
#endif

    static func get(_ account: String) -> String? { getStatus(account).value }
    static func getData(_ account: String) -> Data? { getDataStatus(account).value }

    /// Reads the item and returns the raw OSStatus so callers can distinguish
    /// "not found" (safe to create fresh) from "access denied / locked" (must
    /// NOT overwrite — the secret is still there, just unreadable right now).
    static func getStatus(_ account: String) -> (value: String?, status: OSStatus) {
        let result = getDataStatus(account)
        if let data = result.value {
            return (String(data: data, encoding: .utf8), result.status)
        }
        return (nil, result.status)
    }

    static func getDataStatus(_ account: String) -> (value: Data?, status: OSStatus) {
#if DEBUG
        if let testStore { return testStore.read(account) }
#endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecSuccess, let data = out as? Data {
            return (data, status)
        }
        return (nil, status)
    }

    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        setData(account, Data(value.utf8))
    }

    @discardableResult
    static func setData(_ account: String, _ data: Data) -> Bool {
#if DEBUG
        if let testStore { return testStore.write(account, data) }
#endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // `…ThisDeviceOnly` keeps the pairing secret and signing key off backups
        // and out of any Keychain sync — a shared secret should never leave the
        // machine that way. Set it on both update (migrates existing items) and
        // add.
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func delete(_ account: String) {
#if DEBUG
        if let testStore { testStore.remove(account); return }
#endif
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}

#if DEBUG
/// The Keychain as tests see it. `readError` makes an account fail the way an
/// item owned by another binary does: present, but unreadable.
final class InMemoryKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private(set) var writes: [String] = []
    var readError: [String: OSStatus] = [:]
    var refusesWrites = false

    func read(_ account: String) -> (value: Data?, status: OSStatus) {
        lock.lock(); defer { lock.unlock() }
        if let status = readError[account] { return (nil, status) }
        guard let data = items[account] else { return (nil, errSecItemNotFound) }
        return (data, errSecSuccess)
    }

    func write(_ account: String, _ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !refusesWrites else { return false }
        items[account] = data
        writes.append(account)
        return true
    }

    func remove(_ account: String) {
        lock.lock(); items[account] = nil; lock.unlock()
    }
}
#endif
