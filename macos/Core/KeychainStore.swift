import Foundation
import Security

public enum KeychainStore {
    public static let service = "app.sat.macos"

    public static func saveData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SatError(code: StatusCode.io, message: "Keychain save failed (status \(addStatus))")
            }
        } else if status != errSecSuccess {
            throw SatError(code: StatusCode.io, message: "Keychain update failed (status \(status))")
        }
    }

    public static func loadData(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw SatError(code: StatusCode.io, message: "Keychain read failed (status \(status))")
        }
        return item as? Data
    }

    public static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func getOrCreateSelfIdentitySeed() throws -> Data {
        let account = "self.ed25519.seed"
        if let existing = try loadData(account: account), existing.count == 32 {
            return existing
        }
        let (seed, _) = CryptoBox.generateEd25519()
        try saveData(seed, account: account)
        return seed
    }

    public static func macInstallId() -> String {
        let account = "self.install.uuid"
        if let data = try? loadData(account: account), let s = String(data: data, encoding: .utf8), !s.isEmpty {
            return s
        }
        let s = UUID().uuidString
        try? saveData(Data(s.utf8), account: account)
        return s
    }
}
