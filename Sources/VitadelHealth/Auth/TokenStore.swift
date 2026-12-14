import Foundation
import Security

struct StoredToken: Codable, Equatable, Sendable {
    var token: String
    /// Nil until the server has told us. `connect(token:)` only receives the token string.
    var expiresAt: Date?
}

protocol TokenStoring: Sendable {
    func load() -> StoredToken?
    func save(_ token: StoredToken) throws
    func clear()
}

/// Keeps the token in the Keychain, on this device only, readable after the first unlock so
/// background delivery can send while the phone is locked.
final class KeychainTokenStore: TokenStoring, @unchecked Sendable {
    private let service: String
    private let account = "session"

    init(service: String = "com.vitadel.health") {
        self.service = service
    }

    func load() -> StoredToken? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(StoredToken.self, from: data)
    }

    func save(_ token: StoredToken) throws {
        let data = try JSONEncoder().encode(token)
        let update = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw VitadelHealthError.unexpected("The Keychain refused the token (status \(update)).")
        }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw VitadelHealthError.unexpected("The Keychain refused the token (status \(status)).")
        }
    }

    func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
