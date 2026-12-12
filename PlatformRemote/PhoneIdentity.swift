import CryptoKit
import Foundation
import Security

/// This phone's own key, kept in the keychain on this device only (never backed up or synced). The Mac knows the
/// phone by its public half; whoever holds the private half can drive the Mac, so it never leaves the keychain.
enum PhoneIdentity {
    private static var query: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.platform.remote",
        kSecAttrAccount as String: "identity",
    ] }

    static func load() throws -> Curve25519.KeyAgreement.PrivateKey {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = key.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return key
    }
}
