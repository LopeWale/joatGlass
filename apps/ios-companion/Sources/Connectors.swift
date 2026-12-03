import Foundation
import Combine

enum ConnectorKind: String, Codable, CaseIterable, Identifiable {
    case mcp
    case rest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .mcp: return "Streamable HTTP MCP"
        case .rest: return "Custom REST API"
        }
    }
}

enum ConnectorAuthMode: String, Codable, CaseIterable, Identifiable {
    case bearer
    case customHeaders
    case none
    case oauthPKCE

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bearer: return "Bearer Token"
        case .customHeaders: return "Custom Headers"
        case .none: return "None"
        case .oauthPKCE: return "OAuth 2.1 (PKCE)"
        }
    }
}

enum ConnectorApprovalPolicy: String, Codable, CaseIterable, Identifiable {
    case confirmWrites = "confirm_writes"
    case alwaysConfirm = "always_confirm"
    case autoAllow = "auto_allow"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .confirmWrites: return "Confirm writes on G2"
        case .alwaysConfirm: return "Always confirm on G2"
        case .autoAllow: return "Auto-allow"
        }
    }
}

struct ConnectorToolSpec: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var title: String
    var description: String
    var inputSchemaJSON: String
    var readOnlyHint: Bool?
    var destructiveHint: Bool?
    var enabled: Bool
    var approvalOverride: ConnectorApprovalPolicy?
}

struct RESTParamSpec: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var type: String // "string", "integer", "number", "boolean"
    var description: String
    var required: Bool
}

struct RESTActionSpec: Codable, Equatable {
    var httpMethod: String // "GET", "POST", "PUT", "PATCH", "DELETE"
    var description: String
    var parameters: [RESTParamSpec]
    var bodyEncoding: String // "json" | "query"
}

struct ConnectorConfig: Codable, Identifiable, Equatable {
    var id: String
    var slug: String
    var displayTitle: String
    var kind: ConnectorKind
    var enabled: Bool
    var url: String
    var authMode: ConnectorAuthMode
    var approvalPolicy: ConnectorApprovalPolicy
    var shareWithAgentTerminal: Bool
    var discoveredTools: [ConnectorToolSpec]
    var restSpec: RESTActionSpec?
    var lastVerifiedAt: Date?
    var lastError: String?

    var canShareWithAgentTerminal: Bool {
        kind == .mcp && authMode != .oauthPKCE
    }
}

enum ConnectorRunStatus: String, Codable, Equatable {
    case succeeded
    case declined
    case failed

    var label: String {
        switch self {
        case .succeeded: return "Succeeded"
        case .declined: return "Declined on G2"
        case .failed: return "Failed"
        }
    }
}

struct ConnectorRunRecord: Codable, Identifiable, Equatable {
    var id: String
    var timestamp: Date
    var connectorTitle: String
    var toolName: String
    var status: ConnectorRunStatus
    var durationMs: Int
    var summary: String

    init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        connectorTitle: String,
        toolName: String,
        status: ConnectorRunStatus,
        durationMs: Int,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.connectorTitle = connectorTitle
        self.toolName = toolName
        self.status = status
        self.durationMs = max(0, durationMs)
        let compact = summary.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        self.summary = compact.count > 160 ? String(compact.prefix(159)) + "…" : compact
    }
}

enum ConnectorValidationError: LocalizedError, Equatable {
    case invalidSlug(String)
    case reservedSlug(String)
    case duplicateSlug(String)
    case invalidURL(String)
    case insecureNonLoopbackHTTP(String)

    var errorDescription: String? {
        switch self {
        case .invalidSlug:
            return "Connector slug must be 2–24 lowercase letters, digits, hyphens, or underscores, starting with a letter."
        case .reservedSlug(let slug):
            return "The slug '\(slug)' is reserved by JOAT."
        case .duplicateSlug(let slug):
            return "Another connector already uses the slug '\(slug)'."
        case .invalidURL:
            return "Enter a valid HTTPS endpoint URL (e.g. https://publish.joatlabs.dev/mcp)."
        case .insecureNonLoopbackHTTP:
            return "Remote connectors must use HTTPS (plain HTTP is allowed only on localhost / 127.0.0.1)."
        }
    }
}

enum ConnectorPreset {
    static let joatlabsId = "preset-joatlabs"
    static let joatlabsSlug = "joatlabs"
    static let joatlabsURL = "https://publish.joatlabs.dev/mcp"

    static func joatlabsPublisher() -> ConnectorConfig {
        ConnectorConfig(
            id: joatlabsId,
            slug: joatlabsSlug,
            displayTitle: "JOATLABS Publisher",
            kind: .mcp,
            enabled: true,
            url: joatlabsURL,
            authMode: .bearer,
            approvalPolicy: .confirmWrites,
            shareWithAgentTerminal: true,
            discoveredTools: [],
            restSpec: nil,
            lastVerifiedAt: nil,
            lastError: nil
        )
    }
}

@MainActor
final class ConnectorsStore: ObservableObject {
    static let shared = ConnectorsStore()
    static let maxRuns = 50

    private nonisolated static let slugRegex = try! NSRegularExpression(pattern: #"^[a-z][a-z0-9_-]{1,23}$"#)
    private nonisolated static let reservedSlugs: Set<String> = ["joat", "all", "coordinator"]
    private nonisolated static let pureReadExact: Set<String> = ["preview", "status", "schema", "ping", "health", "whoami"]
    private nonisolated static let pureReadPrefixes: [String] = [
        "get_", "list_", "read_", "fetch_", "search_", "find_", "query_", "inspect_", "check_", "preview_", "describe_",
    ]

    @Published private(set) var connectors: [ConnectorConfig] = []
    @Published private(set) var recentRuns: [ConnectorRunRecord] = []

    weak var macTerminal: MacTerminal?
    var onSyncRequested: (([ConnectorConfig]) -> Void)?

    private let directory: URL
    private var connectorsFile: URL { directory.appendingPathComponent("connectors.json") }
    private var runsFile: URL { directory.appendingPathComponent("connector-runs.json") }

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            self.directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        loadFromDisk()
    }

    nonisolated static func validateSlug(_ raw: String) throws -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if reservedSlugs.contains(normalized) {
            throw ConnectorValidationError.reservedSlug(normalized)
        }
        let range = NSRange(normalized.startIndex..., in: normalized)
        guard !normalized.isEmpty, slugRegex.firstMatch(in: normalized, range: range) != nil else {
            throw ConnectorValidationError.invalidSlug(raw)
        }
        return normalized
    }

    nonisolated static func validateEndpointURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              let url = comps.url else {
            throw ConnectorValidationError.invalidURL(raw)
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http" {
            if host == "127.0.0.1" || host == "localhost" || host == "::1" {
                return url
            }
            throw ConnectorValidationError.insecureNonLoopbackHTTP(raw)
        }
        throw ConnectorValidationError.invalidURL(raw)
    }

    nonisolated static func toolRequiresConfirmation(connector: ConnectorConfig, tool: ConnectorToolSpec?) -> Bool {
        let policy = tool?.approvalOverride ?? connector.approvalPolicy
        switch policy {
        case .autoAllow:
            return false
        case .alwaysConfirm:
            return true
        case .confirmWrites:
            if connector.kind == .rest {
                let method = (connector.restSpec?.httpMethod ?? "GET").uppercased()
                return method != "GET" && method != "HEAD"
            }
            if tool?.destructiveHint == true {
                return true
            }
            if tool?.readOnlyHint == true {
                return false
            }
            let lowerName = (tool?.name ?? "").lowercased()
            if pureReadExact.contains(lowerName) {
                return false
            }
            for prefix in pureReadPrefixes where lowerName.hasPrefix(prefix) {
                return false
            }
            return true
        }
    }

    func upsert(_ incoming: ConnectorConfig, secret: ConnectorSecretPayload?) throws {
        var cleaned = incoming
        cleaned.slug = try Self.validateSlug(cleaned.slug)
        let validURL = try Self.validateEndpointURL(cleaned.url)
        cleaned.url = validURL.AbsoluteOrOriginal(cleaned.url)
        cleaned.displayTitle = cleaned.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.displayTitle.isEmpty {
            cleaned.displayTitle = cleaned.slug
        }
        if !cleaned.canShareWithAgentTerminal {
            cleaned.shareWithAgentTerminal = false
        }
        if connectors.contains(where: { $0.slug == cleaned.slug && $0.id != cleaned.id }) {
            throw ConnectorValidationError.duplicateSlug(cleaned.slug)
        }

        if let secret {
            _ = ConnectorsKeychain.save(secret, connectorId: cleaned.id)
        }

        if let idx = connectors.firstIndex(where: { $0.id == cleaned.id }) {
            connectors[idx] = cleaned
        } else {
            connectors.append(cleaned)
        }
        saveConnectorsToDisk()
        triggerMacSyncIfNeeded()
    }

    func setEnabled(id: String, enabled: Bool) {
        guard let idx = connectors.firstIndex(where: { $0.id == id }) else { return }
        connectors[idx].enabled = enabled
        saveConnectorsToDisk()
        triggerMacSyncIfNeeded()
    }

    func remove(id: String) {
        connectors.removeAll { $0.id == id }
        ConnectorsKeychain.delete(connectorId: id)
        saveConnectorsToDisk()
        triggerMacSyncIfNeeded()
    }

    func recordRun(_ record: ConnectorRunRecord) {
        recentRuns.insert(record, at: 0)
        if recentRuns.count > Self.maxRuns {
            recentRuns = Array(recentRuns.prefix(Self.maxRuns))
        }
        saveRunsToDisk()
    }

    func clearRuns() {
        recentRuns = []
        saveRunsToDisk()
    }

    var activeEnabledToolCount: Int {
        connectors.filter(\.enabled).reduce(0) { sum, c in
            switch c.kind {
            case .mcp:
                return sum + c.discoveredTools.filter(\.enabled).count
            case .rest:
                return sum + (c.restSpec != nil ? 1 : 0)
            }
        }
    }

    func homeSummaryLine(macSyncedCount: Int = 0) -> String {
        let active = connectors.filter(\.enabled)
        guard !active.isEmpty else {
            return "Connect MCP & REST APIs — JOATLABS Publisher ready"
        }
        let mcpCount = active.filter { $0.kind == .mcp }.count
        let restCount = active.filter { $0.kind == .rest }.count
        var parts: [String] = []
        if mcpCount > 0 { parts.append("\(mcpCount) MCP\(mcpCount == 1 ? "" : "s") active") }
        if restCount > 0 { parts.append("\(restCount) REST active") }
        let tools = activeEnabledToolCount
        parts.append("\(tools) tool\(tools == 1 ? "" : "s")")
        if macSyncedCount > 0 {
            parts.append("Synced to Mac")
        }
        return parts.joined(separator: " · ")
    }

    private func triggerMacSyncIfNeeded() {
        onSyncRequested?(connectors)
    }

    private func loadFromDisk() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: connectorsFile),
           let decoded = try? decoder.decode([ConnectorConfig].self, from: data) {
            self.connectors = decoded.map { item in
                var copy = item
                if !copy.canShareWithAgentTerminal {
                    copy.shareWithAgentTerminal = false
                }
                return copy
            }
        }
        if let runData = try? Data(contentsOf: runsFile),
           let decodedRuns = try? decoder.decode([ConnectorRunRecord].self, from: runData) {
            self.recentRuns = Array(decodedRuns.prefix(Self.maxRuns))
        }
    }

    private func saveConnectorsToDisk() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(connectors) else { return }
        try? data.write(to: connectorsFile, options: .atomic)
    }

    private func saveRunsToDisk() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(recentRuns) else { return }
        try? data.write(to: runsFile, options: .atomic)
    }
}

private extension URL {
    func AbsoluteOrOriginal(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? absoluteString : trimmed
    }
}
