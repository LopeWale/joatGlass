import SwiftUI

enum ConnectorFormLogic {
    static func suggestSlug(from title: String) -> String {
        let lower = title.lowercased()
        let filtered = lower.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber) { return ch }
            return "_"
        }
        let collapsed = String(filtered)
            .split(separator: "_")
            .joined(separator: "_")
        return String(collapsed.prefix(24))
    }

    static func updatedSlugOnTitleChange(
        _ newTitle: String,
        currentSlug: String,
        slugManuallyEdited: Bool
    ) -> String {
        guard !slugManuallyEdited else { return currentSlug }
        return suggestSlug(from: newTitle)
    }

    static func buildSecretOverride(
        authMode: ConnectorAuthMode,
        rotatedBearerToken: String,
        customHeaders: [(name: String, value: String)]
    ) throws -> ConnectorSecretPayload? {
        switch authMode {
        case .bearer:
            let trimmed = rotatedBearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ConnectorSecretPayload(bearerToken: trimmed, customHeaders: nil, oauth: nil)
        case .customHeaders:
            var map: [String: String] = [:]
            for row in customHeaders where !row.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let valid = try ConnectorsKeychain.validateHeaderName(row.name)
                map[valid] = row.value
            }
            // Return an explicit empty customHeaders map when cleared so `ConnectorsKeychain.save`
            // wipes stale custom header secrets instead of leaving old values behind.
            return ConnectorSecretPayload(bearerToken: nil, customHeaders: map, oauth: nil)
        case .oauthPKCE, .none:
            return nil
        }
    }
}

// MARK: - Home Overview Card

struct HomeConnectorsCard: View {
    @ObservedObject var store: ConnectorsStore
    let macSyncedCount: Int
    let openConnectors: () -> Void

    var body: some View {
        let activeCount = store.connectors.filter(\.enabled).count
        let hasJoatlabs = store.connectors.contains(where: { $0.slug == ConnectorPreset.joatlabsSlug })

        Button(action: openConnectors) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(JoatTheme.accent.opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(JoatTheme.accent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Connectors")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                        if activeCount > 0 {
                            JoatStatusPill(
                                label: "\(activeCount) active",
                                color: JoatTheme.accent
                            )
                            if macSyncedCount > 0 {
                                JoatStatusPill(
                                    label: "Mac synced",
                                    color: JoatTheme.accent,
                                    icon: "checkmark"
                                )
                            }
                        } else if !hasJoatlabs {
                            JoatStatusPill(label: "Preset ready", color: JoatTheme.accent)
                        }
                    }
                    Text(store.homeSummaryLine(macSyncedCount: macSyncedCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(JoatTheme.heroGradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(JoatTheme.heroBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Main Connectors Management Screen

struct ConnectorsView: View {
    @ObservedObject var store: ConnectorsStore
    @ObservedObject private var macTerminal = JOATRuntime.shared.macTerminal

    @State private var showingJoatlabsPreset = false
    @State private var showingAddMCP = false
    @State private var showingAddREST = false
    @State private var editingConnector: ConnectorConfig?
    @State private var syncBanner: String?
    @State private var isSyncingMac = false

    init(store: ConnectorsStore = .shared) {
        self.store = store
    }

    private var hasJoatlabsPresetConfigured: Bool {
        store.connectors.contains(where: { $0.slug == ConnectorPreset.joatlabsSlug })
    }

    var body: some View {
        List {
            if !hasJoatlabsPresetConfigured {
                presetSection
            }

            configuredSection

            if macTerminal.configured {
                macSyncSection
            }

            recentRunsSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(JoatTheme.surface.ignoresSafeArea())
        .navigationTitle("Connectors")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if !hasJoatlabsPresetConfigured {
                        Button {
                            showingJoatlabsPreset = true
                        } label: {
                            Label("Connect JOATLABS Publisher", systemImage: "paperplane.fill")
                        }
                        Divider()
                    }
                    Button {
                        showingAddMCP = true
                    } label: {
                        Label("Add Streamable HTTP MCP Server…", systemImage: "bolt.horizontal.circle")
                    }
                    Button {
                        showingAddREST = true
                    } label: {
                        Label("Add Custom REST API Action…", systemImage: "network")
                    }
                } label: {
                    Label("Add Connector", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showingJoatlabsPreset) {
            JoatlabsPresetSheet(store: store)
        }
        .sheet(isPresented: $showingAddMCP) {
            AddMCPConnectorSheet(store: store)
        }
        .sheet(isPresented: $showingAddREST) {
            AddRESTConnectorSheet(store: store)
        }
        .sheet(item: $editingConnector) { connector in
            ConnectorDetailSheet(initialConnector: connector, store: store)
        }
    }

    // MARK: Sections

    private var presetSection: some View {
        Section {
            JoatHeroCard(
                eyebrow: "1-Tap Preset",
                title: "Connect JOATLABS Publisher",
                subtitle: "Publish blog, paper, and research drafts, PDFs, website builds, and social posts to LinkedIn, X, and Substack Notes directly from Even G2 or your Mac.",
                icon: "paperplane.circle.fill",
                statusColor: JoatTheme.accent,
                actionTitle: "Connect",
                action: { showingJoatlabsPreset = true }
            ) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        JoatStatusPill(label: "publish.joatlabs.dev/mcp", color: JoatTheme.accent, icon: "lock.shield")
                        JoatStatusPill(label: "Confirm writes on G2", color: JoatTheme.accent, icon: "hand.tap")
                        JoatStatusPill(label: "Syncs to Mac", color: JoatTheme.accent, icon: "terminal")
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    private var configuredSection: some View {
        Section {
            if store.connectors.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No connectors added yet")
                        .font(.subheadline.weight(.semibold))
                    Text("Connect JOATLABS Publisher above or tap + to add any remote Streamable HTTP MCP server or Custom REST API action.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(store.connectors) { connector in
                    HStack(alignment: .center, spacing: 12) {
                        Button {
                            editingConnector = connector
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: connector.kind == .mcp ? "bolt.horizontal.circle.fill" : "network")
                                    .font(.title3)
                                    .foregroundStyle(connector.enabled ? JoatTheme.accent : .secondary)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(connector.displayTitle)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        JoatStatusPill(
                                            label: connector.kind == .mcp ? "MCP" : "REST",
                                            color: connector.enabled ? JoatTheme.accent : .secondary
                                        )
                                        if connector.enabled && connector.shareWithAgentTerminal && connector.canShareWithAgentTerminal {
                                            JoatStatusPill(label: "Mac", color: JoatTheme.accent)
                                        }
                                    }
                                    Text(connectorSubtitle(connector))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let err = connector.lastError, !err.isEmpty {
                                        Text(err)
                                            .font(.caption2)
                                            .foregroundStyle(JoatTheme.amber)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Toggle(
                            "",
                            isOn: Binding(
                                get: { connector.enabled },
                                set: { store.setEnabled(id: connector.id, enabled: $0) }
                            )
                        )
                        .labelsHidden()
                        .tint(JoatTheme.accent)
                    }
                    .padding(.vertical, 2)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.remove(id: connector.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("Configured Connectors")
        } footer: {
            Text("Read-only tools run directly inside JOAT's conversation. Mutating or publishing actions require a single touchpad tap on Even G2.")
        }
    }

    private var macSyncSection: some View {
        let synced = macTerminal.state.connectors.filter(\.enabled)
        return Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(synced.isEmpty ? "No MCPs synced to Mac yet" : synced.map(\.title).joined(separator: ", "))
                        .font(.subheadline.weight(.medium))
                    Text("Shared with Claude Code, Codex, and Antigravity over Tailscale.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    isSyncingMac = true
                    syncBanner = nil
                    Task {
                        let ok = await macTerminal.syncConnectors(store.connectors)
                        isSyncingMac = false
                        syncBanner = ok
                            ? "Synced with Mac Agent Terminal."
                            : (macTerminal.actionError ?? "Could not reach Mac Agent Terminal.")
                    }
                } label: {
                    if isSyncingMac {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Sync Now")
                    }
                }
                .buttonStyle(.bordered)
                .tint(JoatTheme.accent)
                .controlSize(.small)
                .disabled(isSyncingMac)
            }
            if let syncBanner, !syncBanner.isEmpty {
                Text(syncBanner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Mac Agent Terminal")
        }
    }

    private var recentRunsSection: some View {
        Section {
            if store.recentRuns.isEmpty {
                Text("No connector tool calls yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.recentRuns) { run in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("\(run.connectorTitle) · \(run.toolName)")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            JoatStatusPill(
                                label: run.status.label,
                                color: statusColor(run.status)
                            )
                        }
                        if !run.summary.isEmpty {
                            Text(run.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            Text(run.timestamp.formatted(date: .abbreviated, time: .shortened))
                            if run.durationMs > 0 {
                                Text("· \(run.durationMs) ms")
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text("Recent Runs")
                Spacer()
                if !store.recentRuns.isEmpty {
                    Button("Clear") {
                        store.clearRuns()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }

    private func connectorSubtitle(_ connector: ConnectorConfig) -> String {
        switch connector.kind {
        case .mcp:
            let enabledTools = connector.discoveredTools.filter(\.enabled).count
            let totalTools = connector.discoveredTools.count
            let toolPart = totalTools == 0 ? "Tap to verify tools" : "\(enabledTools)/\(totalTools) tools"
            return "\(toolPart) · \(connector.approvalPolicy.label)"
        case .rest:
            let method = connector.restSpec?.httpMethod.uppercased() ?? "GET"
            return "\(method) · \(connector.approvalPolicy.label)"
        }
    }

    private func statusColor(_ status: ConnectorRunStatus) -> Color {
        switch status {
        case .succeeded: return JoatTheme.accent
        case .declined: return JoatTheme.amber
        case .failed: return .orange
        }
    }
}

// MARK: - 1-Tap JOATLABS Publisher Preset Sheet

private struct JoatlabsPresetSheet: View {
    @ObservedObject var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss

    @State private var url = ConnectorPreset.joatlabsURL
    @State private var token = ""
    @State private var shareWithMac = true
    @State private var verifying = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Slug") {
                        Text(ConnectorPreset.joatlabsSlug)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    TextField("https://publish.joatlabs.dev/mcp", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(.footnote, design: .monospaced))
                } header: {
                    Text("Streamable HTTP Endpoint")
                }

                Section {
                    SecureField("Paste scoped Bearer token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Scoped Bearer Token")
                } footer: {
                    Text("Stored exclusively in iOS Keychain (AfterFirstUnlockThisDeviceOnly). Recommended scopes: content:read, content:write, publish, jobs:read.")
                }

                Section {
                    Toggle("Share with Mac Agent Terminal", isOn: $shareWithMac)
                } footer: {
                    Text("Automatically registers joatlabs on Claude Code, Codex, and Antigravity with Even G2 touchpad approval on write tools.")
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("JOATLABS Publisher")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(verifying ? "Verifying…" : "Verify & Load Tools") {
                        connectPreset()
                    }
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || verifying)
                }
            }
        }
        .tint(JoatTheme.accent)
    }

    private func connectPreset() {
        verifying = true
        errorMessage = nil
        var cfg = ConnectorPreset.joatlabsPublisher()
        cfg.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.shareWithAgentTerminal = shareWithMac
        let secret = ConnectorSecretPayload(bearerToken: token, customHeaders: nil, oauth: nil)

        Task { @MainActor in
            do {
                let tools = try await MCPClient.shared.discoverTools(for: cfg, secretOverride: secret)
                cfg.discoveredTools = tools
                cfg.lastVerifiedAt = Date()
                cfg.lastError = nil
                try store.upsert(cfg, secret: secret)
                token = ""
                verifying = false
                dismiss()
            } catch {
                verifying = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Add Streamable HTTP MCP Server Sheet

private struct CustomHeaderDraft: Identifiable {
    let id = UUID()
    var name: String = ""
    var value: String = ""
}

private struct AddMCPConnectorSheet: View {
    @ObservedObject var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss

    @State private var displayTitle = ""
    @State private var slug = ""
    @State private var slugManuallyEdited = false
    @State private var url = "https://"
    @State private var authMode: ConnectorAuthMode = .bearer
    @State private var bearerToken = ""
    @State private var customHeaders: [CustomHeaderDraft] = [CustomHeaderDraft()]
    @State private var manualClientId = ""
    @State private var approvalPolicy: ConnectorApprovalPolicy = .confirmWrites
    @State private var shareWithMac = true
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Identity") {
                    TextField("Display name (e.g. Linear, GitHub)", text: $displayTitle)
                        .onChange(of: displayTitle) { _, newValue in
                            slug = ConnectorFormLogic.updatedSlugOnTitleChange(
                                newValue,
                                currentSlug: slug,
                                slugManuallyEdited: slugManuallyEdited
                            )
                        }
                    TextField(
                        "Slug (e.g. linear)",
                        text: Binding(
                            get: { slug },
                            set: { edited in
                                slug = edited
                                slugManuallyEdited = !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }
                        )
                    )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    TextField("https://example.com/mcp", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(.footnote, design: .monospaced))
                }

                Section("Authentication") {
                    Picker("Auth Mode", selection: $authMode) {
                        ForEach(ConnectorAuthMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    switch authMode {
                    case .bearer:
                        SecureField("Bearer token", text: $bearerToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    case .customHeaders:
                        ForEach($customHeaders) { $row in
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Header name (e.g. X-API-Key)", text: $row.name)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.system(.footnote, design: .monospaced))
                                SecureField("Header value", text: $row.value)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        Button {
                            customHeaders.append(CustomHeaderDraft())
                        } label: {
                            Label("Add Header", systemImage: "plus.circle")
                        }
                    case .oauthPKCE:
                        TextField("Optional Client ID (if required)", text: $manualClientId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                        Text("Signs in via ASWebAuthenticationSession (joatbrain://oauth/callback) when you tap Connect.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .none:
                        Text("Connects without authentication headers.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Picker("Even G2 Safety", selection: $approvalPolicy) {
                        ForEach(ConnectorApprovalPolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                    Toggle("Share with Mac Agent Terminal", isOn: $shareWithMac)
                        .disabled(authMode == .oauthPKCE)
                } header: {
                    Text("Permissions & Sync")
                } footer: {
                    if authMode == .oauthPKCE {
                        Text("OAuth PKCE tokens stay on this iPhone; sign in separately on your Mac for browser-OAuth MCPs.")
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("Add MCP Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Connecting…" : "Connect") {
                        saveMCP()
                    }
                    .disabled(saving || slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(JoatTheme.accent)
    }

    private static func suggestSlug(from title: String) -> String {
        let lower = title.lowercased()
        let filtered = lower.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber) { return ch }
            return "_"
        }
        let collapsed = String(filtered)
            .split(separator: "_")
            .joined(separator: "_")
        return String(collapsed.prefix(24))
    }

    private func saveMCP() {
        saving = true
        errorMessage = nil

        Task { @MainActor in
            do {
                let cleanSlug = try ConnectorsStore.validateSlug(slug)
                let _ = try ConnectorsStore.validateEndpointURL(url)
                var headerMap: [String: String] = [:]
                if authMode == .customHeaders {
                    for row in customHeaders where !row.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let validName = try ConnectorsKeychain.validateHeaderName(row.name)
                        headerMap[validName] = row.value
                    }
                }

                var cfg = ConnectorConfig(
                    id: UUID().uuidString,
                    slug: cleanSlug,
                    displayTitle: displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanSlug : displayTitle,
                    kind: .mcp,
                    enabled: true,
                    url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                    authMode: authMode,
                    approvalPolicy: approvalPolicy,
                    shareWithAgentTerminal: authMode == .oauthPKCE ? false : shareWithMac,
                    discoveredTools: [],
                    restSpec: nil,
                    lastVerifiedAt: nil,
                    lastError: nil
                )

                var secret: ConnectorSecretPayload? = nil
                switch authMode {
                case .bearer:
                    secret = ConnectorSecretPayload(bearerToken: bearerToken, customHeaders: nil, oauth: nil)
                case .customHeaders:
                    secret = ConnectorSecretPayload(bearerToken: nil, customHeaders: headerMap, oauth: nil)
                case .oauthPKCE:
                    let oauthBundle = try await MCPOAuthCoordinator.shared.signIn(
                        connector: cfg,
                        manualClientId: manualClientId
                    )
                    secret = ConnectorSecretPayload(bearerToken: nil, customHeaders: nil, oauth: oauthBundle)
                case .none:
                    secret = nil
                }

                let tools = try await MCPClient.shared.discoverTools(for: cfg, secretOverride: secret)
                cfg.discoveredTools = tools
                cfg.lastVerifiedAt = Date()
                try store.upsert(cfg, secret: secret)
                saving = false
                dismiss()
            } catch {
                saving = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Add Custom REST API Action Sheet

private struct RESTParamDraft: Identifiable {
    let id = UUID()
    var name: String = ""
    var type: String = "string"
    var description: String = ""
    var required: Bool = true
}

private struct AddRESTConnectorSheet: View {
    @ObservedObject var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss

    @State private var displayTitle = ""
    @State private var slug = ""
    @State private var slugManuallyEdited = false
    @State private var url = "https://"
    @State private var httpMethod = "GET"
    @State private var bodyEncoding = "json"
    @State private var actionDescription = ""
    @State private var authMode: ConnectorAuthMode = .bearer
    @State private var bearerToken = ""
    @State private var params: [RESTParamDraft] = []
    @State private var approvalPolicy: ConnectorApprovalPolicy = .confirmWrites
    @State private var errorMessage: String?

    private let methods = ["GET", "POST", "PUT", "PATCH", "DELETE"]
    private let paramTypes = ["string", "integer", "number", "boolean"]

    var body: some View {
        NavigationStack {
            Form {
                Section("Endpoint") {
                    TextField("Display name (e.g. Deploy Webhook)", text: $displayTitle)
                        .onChange(of: displayTitle) { _, newValue in
                            slug = ConnectorFormLogic.updatedSlugOnTitleChange(
                                newValue,
                                currentSlug: slug,
                                slugManuallyEdited: slugManuallyEdited
                            )
                        }
                    TextField(
                        "Slug (e.g. deploy_hook)",
                        text: Binding(
                            get: { slug },
                            set: { edited in
                                slug = edited
                                slugManuallyEdited = !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }
                        )
                    )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Picker("HTTP Method", selection: $httpMethod) {
                        ForEach(methods, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("https://api.example.com/items/{id}", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(.footnote, design: .monospaced))
                    if httpMethod != "GET" {
                        Picker("Parameter Encoding", selection: $bodyEncoding) {
                            Text("JSON Body").tag("json")
                            Text("Query String").tag("query")
                        }
                    }
                    TextField("Description for JOAT voice assistant", text: $actionDescription)
                }

                Section("Authentication") {
                    Picker("Auth Mode", selection: $authMode) {
                        Text("Bearer Token").tag(ConnectorAuthMode.bearer)
                        Text("None").tag(ConnectorAuthMode.none)
                    }
                    if authMode == .bearer {
                        SecureField("Bearer token", text: $bearerToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("Parameters") {
                    ForEach($params) { $param in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                TextField("name", text: $param.name)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.system(.subheadline, design: .monospaced))
                                Picker("Type", selection: $param.type) {
                                    ForEach(paramTypes, id: \.self) { Text($0).tag($0) }
                                }
                                .labelsHidden()
                            }
                            TextField("Parameter description", text: $param.description)
                                .font(.caption)
                            Toggle("Required", isOn: $param.required)
                                .font(.caption)
                        }
                    }
                    .onDelete { params.remove(atOffsets: $0) }

                    Button {
                        params.append(RESTParamDraft())
                    } label: {
                        Label("Add Parameter", systemImage: "plus.circle")
                    }
                }

                Section("Even G2 Safety") {
                    Picker("Approval Policy", selection: $approvalPolicy) {
                        ForEach(ConnectorApprovalPolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("Add REST Action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveREST()
                    }
                    .disabled(slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(JoatTheme.accent)
    }

    private func saveREST() {
        errorMessage = nil
        do {
            let cleanSlug = try ConnectorsStore.validateSlug(slug)
            let _ = try ConnectorsStore.validateEndpointURL(url)
            let builtParams = params
                .filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map {
                    RESTParamSpec(
                        name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                        type: $0.type,
                        description: $0.description,
                        required: $0.required
                    )
                }
            let spec = RESTActionSpec(
                httpMethod: httpMethod,
                description: actionDescription.isEmpty ? displayTitle : actionDescription,
                parameters: builtParams,
                bodyEncoding: httpMethod == "GET" ? "query" : bodyEncoding
            )
            let cfg = ConnectorConfig(
                id: UUID().uuidString,
                slug: cleanSlug,
                displayTitle: displayTitle.isEmpty ? cleanSlug : displayTitle,
                kind: .rest,
                enabled: true,
                url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                authMode: authMode,
                approvalPolicy: approvalPolicy,
                shareWithAgentTerminal: false,
                discoveredTools: [],
                restSpec: spec,
                lastVerifiedAt: Date(),
                lastError: nil
            )
            let secret: ConnectorSecretPayload? = authMode == .bearer
                ? ConnectorSecretPayload(bearerToken: bearerToken, customHeaders: nil, oauth: nil)
                : nil
            try store.upsert(cfg, secret: secret)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Existing Connector Detail & Tool Policy Editor Sheet

private struct ConnectorDetailSheet: View {
    @ObservedObject var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ConnectorConfig
    @State private var rotatedBearerToken = ""
    @State private var customHeaders: [CustomHeaderDraft] = []
    @State private var manualClientId = ""
    @State private var refreshing = false
    @State private var confirmDelete = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    init(initialConnector: ConnectorConfig, store: ConnectorsStore) {
        self.store = store
        _draft = State(initialValue: initialConnector)
        let loaded = ConnectorsKeychain.load(connectorId: initialConnector.id)
        if let headers = loaded?.customHeaders, !headers.isEmpty {
            _customHeaders = State(
                initialValue: headers.keys.sorted().map { k in
                    CustomHeaderDraft(name: k, value: headers[k] ?? "")
                }
            )
        } else {
            _customHeaders = State(initialValue: [CustomHeaderDraft()])
        }
    }

    private var hasSavedSecret: Bool {
        ConnectorsKeychain.load(connectorId: draft.id)?.hasAnySecret == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connector") {
                    TextField("Display name", text: $draft.displayTitle)
                    LabeledContent("Slug") {
                        Text(draft.slug)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    TextField("Endpoint URL", text: $draft.url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(.footnote, design: .monospaced))
                    Toggle("Enabled", isOn: $draft.enabled)
                }

                Section("Authentication & Keychain") {
                    Picker("Auth Mode", selection: $draft.authMode) {
                        if draft.kind == .mcp {
                            ForEach(ConnectorAuthMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        } else {
                            Text("Bearer Token").tag(ConnectorAuthMode.bearer)
                            Text("Custom Headers").tag(ConnectorAuthMode.customHeaders)
                            Text("None").tag(ConnectorAuthMode.none)
                        }
                    }

                    switch draft.authMode {
                    case .bearer:
                        HStack {
                            Text("Keychain Token")
                            Spacer()
                            JoatStatusPill(
                                label: hasSavedSecret ? "Saved" : "Missing",
                                color: hasSavedSecret ? JoatTheme.accent : JoatTheme.amber
                            )
                        }
                        SecureField("Paste new Bearer token to rotate", text: $rotatedBearerToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                    case .customHeaders:
                        ForEach($customHeaders) { $row in
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Header name", text: $row.name)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.system(.footnote, design: .monospaced))
                                SecureField("Header value", text: $row.value)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        Button {
                            customHeaders.append(CustomHeaderDraft())
                        } label: {
                            Label("Add Header", systemImage: "plus.circle")
                        }

                    case .oauthPKCE:
                        TextField("Optional Client ID", text: $manualClientId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                        Button {
                            signInOAuth()
                        } label: {
                            Label(hasSavedSecret ? "Re-authenticate OAuth 2.1…" : "Sign In with OAuth 2.1…", systemImage: "person.badge.key")
                        }
                        .disabled(refreshing)

                    case .none:
                        Text("No credentials sent with requests.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Picker("Default Safety Policy", selection: $draft.approvalPolicy) {
                        ForEach(ConnectorApprovalPolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                    Toggle("Share with Mac Agent Terminal", isOn: $draft.shareWithAgentTerminal)
                        .disabled(!draft.canShareWithAgentTerminal)
                } header: {
                    Text("Approval & Mac Sync")
                } footer: {
                    if !draft.canShareWithAgentTerminal {
                        Text(draft.kind == .rest
                            ? "Custom REST actions run directly on iPhone via JOAT's voice assistant."
                            : "OAuth PKCE connectors run directly on iPhone; sign in separately on your Mac if needed.")
                    } else {
                        Text("Synced MCP write tools also route through Even G2's APPROVE TOOL touchpad gate during Mac Agent Terminal sessions.")
                    }
                }

                if draft.kind == .mcp {
                    mcpToolsSection
                }

                if let statusMessage, !statusMessage.isEmpty {
                    Section {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.accent)
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.amber)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Delete Connector", systemImage: "trash")
                    }
                }
            }
            .navigationTitle(draft.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveChanges()
                    }
                    .disabled(refreshing)
                }
            }
            .confirmationDialog(
                "Delete “\(draft.displayTitle)”?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Connector", role: .destructive) {
                    store.remove(id: draft.id)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes this connector, deletes its Keychain credentials on iPhone, and unsyncs it from Mac Agent Terminal.")
            }
        }
        .tint(JoatTheme.accent)
    }

    private var mcpToolsSection: some View {
        Section {
            Button {
                refreshTools()
            } label: {
                HStack {
                    Label(refreshing ? "Verifying & Loading Tools…" : "Verify & Refresh Tools", systemImage: "arrow.clockwise")
                    Spacer()
                    if refreshing {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(refreshing)

            if draft.discoveredTools.isEmpty {
                Text("No tools discovered yet. Tap Verify & Refresh Tools above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach($draft.discoveredTools) { $tool in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(tool.name)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                            Spacer()
                            let needsConfirm = ConnectorsStore.toolRequiresConfirmation(connector: draft, tool: tool)
                            JoatStatusPill(
                                label: needsConfirm ? "Confirm on G2" : "Read-only",
                                color: needsConfirm ? JoatTheme.amber : JoatTheme.accent
                            )
                            Toggle("", isOn: $tool.enabled)
                                .labelsHidden()
                                .tint(JoatTheme.accent)
                        }
                        if !tool.description.isEmpty {
                            Text(tool.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Picker(
                            "Approval Override",
                            selection: Binding<String>(
                                get: { tool.approvalOverride?.rawValue ?? "default" },
                                set: { raw in
                                    tool.approvalOverride = ConnectorApprovalPolicy(rawValue: raw)
                                }
                            )
                        ) {
                            Text("Use Connector Default").tag("default")
                            ForEach(ConnectorApprovalPolicy.allCases) { policy in
                                Text(policy.label).tag(policy.rawValue)
                            }
                        }
                        .font(.caption)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Discovered Tools (\(draft.discoveredTools.count))")
        }
    }

    private func buildPendingSecretOverride() throws -> ConnectorSecretPayload? {
        try ConnectorFormLogic.buildSecretOverride(
            authMode: draft.authMode,
            rotatedBearerToken: rotatedBearerToken,
            customHeaders: customHeaders.map { (name: $0.name, value: $0.value) }
        )
    }

    private func refreshTools() {
        refreshing = true
        errorMessage = nil
        statusMessage = nil

        Task { @MainActor in
            do {
                let overrideSecret = try buildPendingSecretOverride()
                let discovered = try await MCPClient.shared.discoverTools(for: draft, secretOverride: overrideSecret)
                draft.discoveredTools = discovered
                draft.lastVerifiedAt = Date()
                draft.lastError = nil
                statusMessage = "Verified \(discovered.count) tools. Tap Save to apply."
                refreshing = false
            } catch {
                draft.lastError = error.localizedDescription
                errorMessage = error.localizedDescription
                refreshing = false
            }
        }
    }

    private func signInOAuth() {
        refreshing = true
        errorMessage = nil
        statusMessage = nil

        Task { @MainActor in
            do {
                let bundle = try await MCPOAuthCoordinator.shared.signIn(
                    connector: draft,
                    manualClientId: manualClientId
                )
                let secret = ConnectorSecretPayload(bearerToken: nil, customHeaders: nil, oauth: bundle)
                let discovered = try await MCPClient.shared.discoverTools(for: draft, secretOverride: secret)
                draft.discoveredTools = discovered
                draft.lastVerifiedAt = Date()
                draft.lastError = nil
                try store.upsert(draft, secret: secret)
                statusMessage = "Signed in and loaded \(discovered.count) tools."
                refreshing = false
            } catch {
                errorMessage = error.localizedDescription
                refreshing = false
            }
        }
    }

    private func saveChanges() {
        errorMessage = nil
        do {
            let overrideSecret = try buildPendingSecretOverride()
            try store.upsert(draft, secret: overrideSecret)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
