import Foundation

#if canImport(Security)
import Security
#endif

enum APTCredentialError: LocalizedError {
    case invalidUsername
    case invalidPassword
    case keychainStatus(Int32)
    case malformedStoredValue

    var errorDescription: String? {
        switch self {
        case .invalidUsername: return "APT 用户名无效：不能为空、不能包含冒号或换行，且长度不超过 256 字节。"
        case .invalidPassword: return "APT 密码无效：不能为空、不能包含换行，且长度不超过 1024 字节。"
        case .keychainStatus(let status): return "APT 凭据钥匙串操作失败（\(status)）。"
        case .malformedStoredValue: return "钥匙串中的 APT 凭据格式无效，已拒绝使用。"
        }
    }
}

/// Credentials are deliberately not part of QuickSource/UserDefaults Codable data.
/// They are held in memory only while the repository view is active and persisted
/// exclusively in this device's Keychain.
struct APTRepositoryCredentials: Codable, Equatable {
    let username: String
    let password: String

    init(username: String, password: String) throws {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, user.utf8.count <= 256, !user.contains(":"),
              !user.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw APTCredentialError.invalidUsername
        }
        guard !password.isEmpty, password.utf8.count <= 1024,
              !password.unicodeScalars.contains(where: { $0.value == 10 || $0.value == 13 || $0.value == 0 }) else {
            throw APTCredentialError.invalidPassword
        }
        self.username = user
        self.password = password
    }

    var authorizationHeader: String {
        "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }
}

enum APTCredentialForwardingPolicy {
    /// Basic credentials may only be sent inside the configured HTTPS repository root.
    static func mayForward(root: URL, candidate: URL) -> Bool {
        URLScope.contains(root: root, candidate: candidate)
    }
}

enum APTRepositoryCredentialVault {
    private static let service = "org.ipasigner.private.apt-repository"

    static func save(_ credentials: APTRepositoryCredentials, sourceID: UUID) throws {
        #if canImport(Security)
        let data = try JSONEncoder().encode(credentials)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID.uuidString,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let match: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: sourceID.uuidString
            ]
            let update = SecItemUpdate(match as CFDictionary,
                                       [kSecValueData as String: data] as CFDictionary)
            guard update == errSecSuccess else { throw APTCredentialError.keychainStatus(Int32(update)) }
        } else if status != errSecSuccess {
            throw APTCredentialError.keychainStatus(Int32(status))
        }
        #else
        throw APTCredentialError.keychainStatus(-4)
        #endif
    }

    static func load(sourceID: UUID) throws -> APTRepositoryCredentials? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw APTCredentialError.keychainStatus(Int32(status))
        }
        guard let decoded = try? JSONDecoder().decode(APTRepositoryCredentials.self, from: data),
              let checked = try? APTRepositoryCredentials(username: decoded.username, password: decoded.password) else {
            throw APTCredentialError.malformedStoredValue
        }
        return checked
        #else
        return nil
        #endif
    }

    static func remove(sourceID: UUID) throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw APTCredentialError.keychainStatus(Int32(status))
        }
        #endif
    }
}
