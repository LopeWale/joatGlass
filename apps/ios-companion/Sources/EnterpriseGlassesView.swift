import SwiftUI
import UniformTypeIdentifiers

// MARK: - Home Card

struct EnterpriseGlassesCard: View {
    @ObservedObject var session: EnterpriseG2SessionManager
    @ObservedObject private var settings = JOATSettings.shared
    @State private var showSheet = false

    var body: some View {
        Button {
            showSheet = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: session.isReady ? "eyeglasses" : "dot.radiowaves.left.and.right")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(session.isReady ? JoatTheme.accent : .secondary)
                    .frame(width: 34, height: 34)
                    .background(JoatTheme.accent.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Enterprise G2 Direct BLE")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if session.isReady {
                            Text("READY")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(JoatTheme.accent.opacity(0.14))
                                .foregroundStyle(JoatTheme.accent)
                                .clipShape(Capsule())
                        }
                    }
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showSheet) {
            EnterpriseGlassesSheet(session: session)
        }
    }

    private var statusSubtitle: String {
        if let sn = session.readySerialNumber {
            return "Connected to \(EnterpriseLicenseStore.maskSerial(sn)) · HB \(session.heartbeatCount) · Role \(session.lastSpeakerRole)"
        }
        if let summary = session.licenseSummary {
            return "Direct BLE · \(summary.count) licensed G2 (\(summary.appID))"
        }
        return "Tap to import com.joat.brain.licenses.json or pair G2"
    }
}

// MARK: - Full Enterprise G2 Hardware, License, Pairing & OTA Sheet

struct EnterpriseGlassesSheet: View {
    @ObservedObject var session: EnterpriseG2SessionManager
    @ObservedObject private var enterpriseSettings = JOATSettings.shared.enterprise
    @Environment(\.dismiss) private var dismiss

    @State private var showLicenseImporter = false
    @State private var showPasteLicense = false
    @State private var pastedLicenseText = ""
    @State private var pasteError: String?

    @State private var showOtaImporter = false
    @State private var showAdvancedOta = false
    @State private var pendingOtaData: Data?
    @State private var pendingOtaMeta: G2OtaPackageMetadata?
    @State private var otaValidationError: String?
    @State private var showOtaConfirm = false

    var body: some View {
        NavigationStack {
            List {
                behaviorSection
                licenseSection
                scannerSection
                savedPairsSection
                imageCompressionSection
                clockAndSessionSection
                otaSection
            }
            .navigationTitle("Enterprise G2")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showLicenseImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .failure(let err):
                    session.reportUIError("License import failed: \(err.localizedDescription)")
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        _ = try session.importLicenseJSON(data)
                    } catch {
                        session.reportUIError("License import failed: \(error.localizedDescription)")
                    }
                }
            }
            .fileImporter(
                isPresented: $showOtaImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    otaValidationError = "Could not read selected file."
                    return
                }
                do {
                    let meta = try G2OtaPackageInspector.inspect(data)
                    otaValidationError = nil
                    pendingOtaData = data
                    pendingOtaMeta = meta
                    showOtaConfirm = true
                } catch {
                    pendingOtaData = nil
                    pendingOtaMeta = nil
                    otaValidationError = error.localizedDescription
                }
            }
            .sheet(isPresented: $showPasteLicense) {
                pasteLicenseSheet
            }
            .alert("Install Verified G2 Firmware?", isPresented: $showOtaConfirm) {
                Button("Install \(pendingOtaMeta?.targetVersion ?? "")") {
                    if let data = pendingOtaData, let meta = pendingOtaMeta {
                        session.startFirmwareOTA(firmwareData: data, targetVersion: meta.targetVersion)
                    }
                    pendingOtaData = nil
                    pendingOtaMeta = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingOtaData = nil
                    pendingOtaMeta = nil
                }
            } message: {
                if let meta = pendingOtaMeta {
                    Text("Verified .evenota package (\(meta.rawVersion), \(meta.componentCount) components, \(meta.byteCount / 1024) KB). Both temples will flash and reboot automatically.")
                } else {
                    Text("Both temples will flash and reboot automatically.")
                }
            }
        }
    }

    private var behaviorSection: some View {
        Section {
            Toggle("Auto-reconnect saved G2", isOn: $enterpriseSettings.autoConnectSavedPair)
            Toggle("Auto-sync clock on connect", isOn: $enterpriseSettings.autoSyncTimeOnConnect)
        } header: {
            Text("Direct BLE Behavior")
        } footer: {
            Text("JOAT Brain connects directly to your G2 temples over Bluetooth LE using EvenDevicesSDK. The Even Realities consumer app is not required.")
        }
    }

    private var licenseSection: some View {
        Section("Enterprise License (com.joat.brain)") {
            if let summary = session.licenseSummary {
                LabeledContent("Portal App ID") {
                    HStack(spacing: 6) {
                        Text(summary.appID)
                            .font(.caption.monospaced())
                        Image(systemName: summary.matchesExpectedBundleID ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(summary.matchesExpectedBundleID ? JoatTheme.accent : .orange)
                    }
                }
                LabeledContent("Licensed Devices") {
                    Text("\(summary.count)")
                }
                ForEach(summary.serialNumbers, id: \.self) { sn in
                    HStack {
                        Text(EnterpriseLicenseStore.maskSerial(sn))
                            .font(.body.monospaced())
                        Spacer()
                        if session.readySerialNumber == sn {
                            Text("Connected")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(JoatTheme.accent)
                        }
                    }
                }
            } else {
                Text("No enterprise license loaded yet. Import your com.joat.brain.licenses.json file from the Even developer portal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                showLicenseImporter = true
            } label: {
                Label("Import .licenses.json File", systemImage: "doc.badge.plus")
            }

            Button {
                pasteError = nil
                pastedLicenseText = ""
                showPasteLicense = true
            } label: {
                Label("Paste License JSON", systemImage: "doc.on.clipboard")
            }

            if let err = session.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var scannerSection: some View {
        Section("G2 Bluetooth Pairing") {
            HStack {
                Text("Bluetooth")
                Spacer()
                Text(session.bluetoothState.humanDescription)
                    .font(.caption.monospaced())
                    .foregroundStyle(session.bluetoothState == .poweredOn ? JoatTheme.accent : .orange)
            }
            if session.bluetoothState == .unauthorized {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open iOS Bluetooth Settings", systemImage: "gear")
                }
            }
            HStack {
                Text("Connection State")
                Spacer()
                let displayedPhase: String = session.hasAuthenticatedPair
                    ? (session.isReady ? EnterpriseConnectionPhase.ready.rawValue : "syncing clock…")
                    : session.overallPhase.rawValue
                let phaseColor: Color = {
                    if session.hasAuthenticatedPair { return JoatTheme.accent }
                    switch session.overallPhase {
                    case .ready: return JoatTheme.accent
                    case .failed: return .red
                    case .connecting, .waitingForForeground, .enterpriseAuthorizing, .businessAuthenticating, .retrying:
                        return .orange
                    case .discovered, .disconnected:
                        return .secondary
                    }
                }()
                Text(displayedPhase)
                    .font(.caption.monospaced())
                    .foregroundStyle(phaseColor)
            }
            HStack {
                Text("Temples")
                Spacer()
                Text("L: \(session.leftPhase.rawValue) · R: \(session.rightPhase.rawValue)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if session.scanning {
                Button("Stop Scanning") { session.stopScan() }
            } else {
                Button {
                    session.startScan()
                } label: {
                    Label("Scan for G2 Glasses", systemImage: "antenna.radiowaves.left.and.right")
                }
            }

            if session.hasAuthenticatedPair {
                Button("Disconnect Active G2", role: .destructive) {
                    session.disconnect()
                }
            }

            ForEach(session.candidates) { c in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(EnterpriseLicenseStore.maskSerial(c.serialNumber))
                                .font(.subheadline.monospaced().weight(.semibold))
                            if c.isLicensed {
                                Text("Licensed")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(JoatTheme.accent.opacity(0.14))
                                    .foregroundStyle(JoatTheme.accent)
                                    .clipShape(Capsule())
                            }
                        }
                        Text("Left: \(c.leftEndpoint != nil ? "●" : "○")   Right: \(c.rightEndpoint != nil ? "●" : "○")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    let isActiveCandidate = (session.readySerialNumber == c.serialNumber)
                    Button(isActiveCandidate ? "Connected" : "Connect") {
                        session.connect(serialNumber: c.serialNumber)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(JoatTheme.accent)
                    .disabled(isActiveCandidate || session.isConnectInProgressOrRetrying || !c.hasBothSides || !c.isLicensed)
                }
            }
        }
    }

    private var savedPairsSection: some View {
        Section("Remembered G2 Pairs") {
            if enterpriseSettings.allSavedPairs.isEmpty {
                Text("None saved yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(enterpriseSettings.allSavedPairs) { pair in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(EnterpriseLicenseStore.maskSerial(pair.serialNumber))
                                .font(.subheadline.monospaced())
                            Text(pair.lastConnectedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        let isActiveSaved = (session.readySerialNumber == pair.serialNumber)
                        Button(isActiveSaved ? "Connected" : "Reconnect") {
                            session.connectSavedPair(pair)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isActiveSaved || session.isConnectInProgressOrRetrying)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Forget", role: .destructive) {
                            enterpriseSettings.removeSavedPair(for: pair.serialNumber)
                        }
                    }
                }
            }
        }
    }

    private var imageCompressionSection: some View {
        Section {
            Picker("Image Compression", selection: Binding(
                get: { enterpriseSettings.imageCompressionMode },
                set: { session.applyImageCompressionMode($0) }
            )) {
                ForEach(EnterpriseImageCompressionMode.userSelectableCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Button {
                session.testImageCompressionOnHardware(mode: enterpriseSettings.imageCompressionMode)
            } label: {
                Label(
                    session.imageProbeRunning ? "Testing on Glasses…" : "Test Selected Mode on Glasses",
                    systemImage: "photo.badge.checkmark"
                )
            }
            .disabled(!session.isReady || session.imageProbeRunning)

            if session.imageProbeStatus != nil {
                Button {
                    session.restoreWorkspaceOnGlasses()
                } label: {
                    Label("Restore Normal Glasses HUD", systemImage: "arrow.uturn.backward")
                }
                .disabled(!session.isReady)
            }

            if let metric = session.lastImageMetric {
                LabeledContent("Last Tile") {
                    Text("\(metric.containerName) · \(metric.mode.shortLabel)")
                        .font(.caption.monospaced())
                }
                LabeledContent("Payload / Chunks") {
                    Text("\(metric.rawBytes) B → \(metric.wireBytes) B (\(metric.chunks) ch)")
                        .font(.caption.monospaced())
                }
                LabeledContent("BLE Transfer Time") {
                    Text("\(metric.durationMs) ms\(metric.succeeded ? "" : " (\(metric.errorSummary ?? "err"))")")
                        .font(.caption.monospaced())
                        .foregroundStyle(metric.succeeded ? JoatTheme.accent : .red)
                }
            }
            LabeledContent("Uploads / Failures") {
                Text("\(session.imageUploadCount) ok · \(session.imageFailureCount) failed")
                    .font(.caption.monospaced())
            }
            if let notice = session.lz4FallbackNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let probe = session.imageProbeStatus {
                Text(probe)
                    .font(.caption)
                    .foregroundStyle(probe.hasPrefix("ACK OK") ? JoatTheme.accent : .secondary)
            }
        } header: {
            Text("Image Transfer & LZ4")
        } footer: {
            Text("EvenDevicesSDK sends images serially over BLE without built-in LZ4. Use 'Test Selected Mode on Glasses' to verify which LZ4 mode your G2 firmware renders (5-15x faster than raw BMP4); firmware rejections automatically fall back to safe BMP4.")
        }
    }

    private var clockAndSessionSection: some View {
        Section {
            LabeledContent("Heartbeats Confirmed", value: "\(session.heartbeatCount)")
            LabeledContent("4-Mic Speaker Role", value: session.lastSpeakerRole)
            LabeledContent("BLE RTT (Page / Text / Img)") {
                let p = session.lastPageRttMs.map { "\($0)ms" } ?? "—"
                let t = session.avgTextRttMs.map { "\($0)ms" } ?? (session.lastTextRttMs.map { "\($0)ms" } ?? "—")
                let i = session.avgImageRttMs.map { "\($0)ms" } ?? (session.lastImageMetric.map { "\($0.durationMs)ms" } ?? "—")
                Text("\(p) / \(t) / \(i)")
                    .font(.caption.monospaced())
            }
            if let gMs = session.lastGestureToAckMs {
                LabeledContent("Gesture → Glass ACK") {
                    Text("\(gMs) ms")
                        .font(.caption.monospaced())
                        .foregroundStyle(gMs < 500 ? JoatTheme.accent : .orange)
                }
            }
            LabeledContent("BLE Cmds / .busy Retries") {
                Text("\(session.totalBleCommands) · \(session.busyCollisionCount) busy")
                    .font(.caption.monospaced())
            }
            LabeledContent("Last Clock Sync") {
                if let syncedAt = session.lastClockSyncAt {
                    Text(syncedAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospaced())
                } else {
                    Text("Not synced yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if session.clockDriftDetected {
                LabeledContent("Clock Status") {
                    Text("Time change detected — sync recommended")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Button {
                session.syncClockNow()
            } label: {
                Label("Sync Glasses Clock Now", systemImage: "clock.arrow.circlepath")
            }
            .disabled(!session.isReady)
        } header: {
            Text("Glasses Clock & Session")
        } footer: {
            Text("Syncing briefly pauses the glasses display while the temple clock updates, then restores your current screen.")
        }
    }

    private var otaSection: some View {
        Section("Advanced") {
            DisclosureGroup("Manual Firmware Update (.evenota)", isExpanded: $showAdvancedOta) {
                Text("EvenDevicesSDK does not download firmware automatically. Only use this if Even Realities Enterprise Support sends you an official .evenota package for your G2 glasses.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)

                if let ota = session.otaEvent {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Phase: \(ota.phase) (\(Int((ota.progress * 100).rounded()))%)")
                            .font(.caption.monospaced())
                        ProgressView(value: min(1, max(0, ota.progress)))
                        if let lv = ota.leftVersion, let rv = ota.rightVersion {
                            Text("L: \(lv) · R: \(rv)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let f = ota.failure {
                            Text("Failure: \(f)")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    if ota.phase != "succeeded" && ota.phase != "failed" && ota.phase != "cancelled" {
                        Button("Cancel OTA", role: .destructive) {
                            session.cancelFirmwareOTA()
                        }
                    }
                }

                if let otaValidationError {
                    Text(otaValidationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    otaValidationError = nil
                    showOtaImporter = true
                } label: {
                    Label("Select Local .evenota File…", systemImage: "folder")
                }
                .disabled(!session.isReady)
            }
        }
    }

    private var pasteLicenseSheet: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("Paste the full JSON contents of your com.joat.brain.licenses.json file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TextEditor(text: $pastedLicenseText)
                    .font(.caption.monospaced())
                    .padding(8)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                if let pasteError {
                    Text(pasteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .navigationTitle("Paste License JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { showPasteLicense = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        do {
                            _ = try session.importLicenseJSON(Data(pastedLicenseText.utf8))
                            showPasteLicense = false
                        } catch {
                            pasteError = error.localizedDescription
                        }
                    }
                    .disabled(pastedLicenseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
