import Foundation
import Security

public enum KeychainStoreError: Error, LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidCredentialsFile

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status): "Keychain 操作失败（OSStatus: \(status)）"
        case .invalidCredentialsFile: "凭据文件中没有找到有效 authToken"
        }
    }
}

public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String = "com.freebuff2api.local") {
        self.service = service
    }

    public func read(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainStoreError.unexpectedStatus(status) }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound { throw KeychainStoreError.unexpectedStatus(updateStatus) }

        var insertQuery = query
        insertQuery[kSecValueData as String] = data
        let insertStatus = SecItemAdd(insertQuery as CFDictionary, nil)
        guard insertStatus == errSecSuccess else { throw KeychainStoreError.unexpectedStatus(insertStatus) }
    }

    public func saveTokens(_ tokens: [String]) throws {
        let normalized = tokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 8 }
        guard !normalized.isEmpty else { throw KeychainStoreError.invalidCredentialsFile }
        try save(normalized.joined(separator: "\n"), account: "auth-token")
    }

    public func readTokens() throws -> [String] {
        guard let value = try read(account: "auth-token") else { return [] }
        return value.split { $0 == "," || $0 == "\n" }.map(String.init).filter { $0.count > 8 }
    }

    /// Adds new tokens to the stored set without touching the rest.
    public func addTokens(_ newTokens: [String]) throws {
        let existing = try readTokens()
        var seen = Set(existing)
        var merged = existing
        for token in newTokens {
            let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.count > 8, seen.insert(normalized).inserted {
                merged.append(normalized)
            }
        }
        if merged.isEmpty { return }
        try saveTokens(merged)
    }

    /// Removes a single token; deletes the Keychain item when none remain.
    public func removeToken(_ token: String) throws {
        var tokens = try readTokens()
        guard tokens.contains(token) else { return }
        tokens.removeAll { $0 == token }
        if tokens.isEmpty {
            try delete(account: "auth-token")
        } else {
            try saveTokens(tokens)
        }
    }

    /// Imports legacy credential JSON without returning or logging token contents.
    public func importTokens(from url: URL) throws -> [String] {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KeychainStoreError.invalidCredentialsFile
        }
        var tokens: [String] = []
        var seen = Set<String>()
        func append(_ value: Any?) {
            guard let token = value as? String else { return }
            let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.count > 8, seen.insert(normalized).inserted { tokens.append(normalized) }
        }
        append(root["authToken"])
        if let defaultAccount = root["default"] as? [String: Any] { append(defaultAccount["authToken"]) }
        if let accounts = root["accounts"] as? [String: Any] {
            for account in accounts.values {
                if let object = account as? [String: Any] { append(object["authToken"]) }
            }
        }
        guard !tokens.isEmpty else { throw KeychainStoreError.invalidCredentialsFile }
        return tokens
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }
}
