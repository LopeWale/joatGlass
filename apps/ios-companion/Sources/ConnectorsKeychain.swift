import Foundation
import Security

/// OAuth 2.1 + PKCE token bundle persisted exclusively in Keychain.
struct OAuthTokenBundle: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var tokenEndpoint: String?
    var clientId: String?
    var clientSecret: String?
}

/// Secret credentials for an MCP or REST connector, stored exclusively in Keychain
/// (`service: "com.joat.connectors"`, never written to `connectors.json` or logs).
struct ConnectorSecretPayload: Codable, Equatable {
    var bearerToken: String?
    var customHeaders: [String: String]?
    var oauth: OAuthTokenBundle?

    var hasAnySecret: Bool {
        if let b = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty { return true }
        if let h = customHeaders, !h.isEmpty { return true }
        if let o = oauth, !o.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }
}

enum ConnectorsKeychainError: LocalizedError, Equatable {
    case invalidHeaderName(String)
    case forbiddenHeader(String)
    case missingCredentials(String)

    var errorDescription: String? {
        switch self {
        case .invalidHeaderName(let name):
            return "Invalid HTTP header name '\(name)'. Use letters, digits, and hyphens only."
        case .forbiddenHeader(let name):
            return "HTTP header '\(name)' is reserved by the transport and cannot be overridden."
        case .missingCredentials(let title):
            return "Missing credentials for '\(title)'. Add a token or sign in via JOAT Brain › Connectors."
        }
    }
}

enum ConnectorsKeychain {
    static let service = "com.joat.connectors"

    private static let headerNameRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9-]{1,64}$"#)
    private static let forbiddenHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection",
        "keep-alive", "upgrade", "te", "trailer", "proxy-authorization",
    ]

    /// Fallback in-memory secret store used only when unsigned test binaries lack Keychain
    /// entitlements (`errSecMissingEntitlement = -34018`).
    private static let memoryLock = NSLock()
    private static var fallbackMemory: [String: Data] = [:]

    private static func accountKey(_ connectorId: String) -> String {
        "connector.\(connectorId)"
    }

    static func normalizeToken(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("bearer ") {
            s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sanitizeHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validateHeaderName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard !trimmed.isEmpty, headerNameRegex.firstMatch(in: trimmed, range: range) != nil else {
            throw ConnectorsKeychainError.invalidHeaderName(raw)
        }
        if forbiddenHeaders.contains(trimmed.lowercased()) {
            throw ConnectorsKeychainError.forbiddenHeader(trimmed)
        }
        return trimmed
    }

    @discardableResult
    static func save(_ payload: ConnectorSecretPayload, connectorId: String) -> Bool {
        var clean = payload
        if let b = clean.bearerToken {
            let norm = normalizeToken(b)
            clean.bearerToken = norm.isEmpty ? nil : norm
        }
        if let rawHeaders = clean.customHeaders {
            var sanitized: [String: String] = [:]
            for (k, v) in rawHeaders {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = sanitizeHeaderValue(v)
                if !key.isEmpty, !val.isEmpty {
                    sanitized[key] = val
                }
            }
            clean.customHeaders = sanitized.isEmpty ? nil : sanitized
        }
        guard let data = try? JSONEncoder().encode(clean) else { return false }
        let account = accountKey(connectorId)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess {
            memoryLock.lock()
            fallbackMemory.removeValue(forKey: account)
            memoryLock.unlock()
            return true
        }
        if status == errSecDuplicateItem {
            let updateAttrs: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            if SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary) == errSecSuccess {
                return true
            }
        }
        if status == -34018 {
            memoryLock.lock()
            fallbackMemory[account] = data
            memoryLock.unlock()
            return true
        }
        return false
    }

    static func load(connectorId: String) -> ConnectorSecretPayload? {
        let account = accountKey(connectorId)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let decoded = try? JSONDecoder().decode(ConnectorSecretPayload.self, from: data) {
            return decoded
        }
        memoryLock.lock()
        let memData = fallbackMemory[account]
        memoryLock.unlock()
        if let memData,
           let decoded = try? JSONDecoder().decode(ConnectorSecretPayload.self, from: memData) {
            return decoded
        }
        return nil
    }

    static func delete(connectorId: String) {
        let account = accountKey(connectorId)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        memoryLock.lock()
        fallbackMemory.removeValue(forKey: account)
        memoryLock.unlock()
    }

    static func resolvedHeaders(
        for connector: ConnectorConfig,
        secretOverride: ConnectorSecretPayload? = nil
    ) throws -> [String: String] {
        let secret = secretOverride ?? load(connectorId: connector.id)
        var headers: [String: String] = [:]

        switch connector.authMode {
        case .none:
            break

        case .bearer:
            guard let raw = secret?.bearerToken else {
                throw ConnectorsKeychainError.missingCredentials(connector.displayTitle)
            }
            let token = normalizeToken(raw)
            guard !token.isEmpty else {
                throw ConnectorsKeychainError.missingCredentials(connector.displayTitle)
            }
            headers["Authorization"] = "Bearer \(token)"

        case .customHeaders:
            if let custom = secret?.customHeaders {
                for (rawName, rawVal) in custom {
                    let validName = try validateHeaderName(rawName)
                    let cleanVal = sanitizeHeaderValue(rawVal)
                    if !cleanVal.isEmpty {
                        headers[validName] = cleanVal
                    }
                }
            }
            if headers["Authorization"] == nil,
               let rawToken = secret?.bearerToken {
                let token = normalizeToken(rawToken)
                if !token.isEmpty {
                    headers["Authorization"] = "Bearer \(token)"
                }
            }
            if headers.isEmpty {
                throw ConnectorsKeychainError.missingCredentials(connector.displayTitle)
            }

        case .oauthPKCE:
            guard let access = secret?.oauth?.accessToken else {
                throw ConnectorsKeychainError.missingCredentials(connector.displayTitle)
            }
            let token = normalizeToken(access)
            guard !token.isEmpty else {
                throw ConnectorsKeychainError.missingCredentials(connector.displayTitle)
            }
            headers["Authorization"] = "Bearer \(token)"
        }

        return headers
    }
}
