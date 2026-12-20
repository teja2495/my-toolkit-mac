import Foundation
import Security

/// The private key that identifies this Mac to paired phones, kept in the login Keychain, where other
/// apps can't read it without the user's approval.
enum PhoneBridgeIdentityKeychain {
    struct Failure: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            "Couldn't use the pairing key in the Keychain (\(status))."
        }
    }

    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.tk.toolkit.mac.phone-bridge",
        kSecAttrAccount as String: "identity-key"
    ]

    /// nil only when there is no saved key.
    static func data() throws -> Data? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return data
    }

    static func save(_ data: Data) throws {
        let update = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure(status: update) }
        var new = item
        new[kSecAttrLabel as String] = "Toolkit phone pairing key"
        new[kSecValueData as String] = data
        let add = SecItemAdd(new as CFDictionary, nil)
        guard add == errSecSuccess else { throw Failure(status: add) }
    }
}
