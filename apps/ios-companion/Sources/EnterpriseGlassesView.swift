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
            return "\(settings.enterprise.transportChoice.title) · \(summary.count) licensed G2 (\(summary.appID))"
        }
        return "Tap to import com.joat.brain.licenses.json or switch transport"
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
    @State private var pendingOtaData: Data?
    @State private var targetOtaVersion = ""
    @State private var showOtaVersionPrompt = false

    var body: some View {
        NavigationStack {
            List {
                transportSection
                licenseSection
                scannerSection
                savedPairsSection
                imageCompressionSection
                actionsAndTelemetrySection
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
                guard case .success(let urls) = result, let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    _ = try? session.importLicenseJSON(data)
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
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    pendingOtaData = data
                    showOtaVersionPrompt = true
                }
            }
            .sheet(isPresented: $showPasteLicense) {
                pasteLicenseSheet
            }
            .alert("Firmware Target Version", isPresented: $showOtaVersionPrompt) {
                TextField("e.g. 2.5.1", text: $targetOtaVersion)
                Button("Start OTA") {
                    if let data = pendingOtaData, !targetOtaVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        session.startFirmwareOTA(
                            firmwareData: data,
                            targetVersion: targetOtaVersion.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    pendingOtaData = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingOtaData = nil
                }
            } message: {
                Text("Enter the target firmware version label matching your .evenota package.")
            }
        }
    }

    private var transportSection: some View {
        Section {
            Picker("Glasses Transport", selection: $enterpriseSettings.transportChoice) {
                ForEach(GlassesTransportChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            Toggle("Auto-reconnect saved G2", isOn: $enterpriseSettings.autoConnectSavedPair)
            Toggle("Auto-sync clock on connect", isOn: $enterpriseSettings.autoSyncTimeOnConnect)
        } header: {
            Text("Transport & Behavior")
        } footer: {
            Text("Direct Enterprise BLE connects JOAT Brain straight to your G2 temples without the Even Realities consumer app or WebView.")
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
                Text("Connection State")
                Spacer()
                Text(session.overallPhase.rawValue)
                    .font(.caption.monospaced())
                    .foregroundStyle(session.isReady ? JoatTheme.accent : .secondary)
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

            if session.isReady {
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
                    Button("Connect") {
                        session.connect(serialNumber: c.serialNumber)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(JoatTheme.accent)
                    .disabled(!c.hasBothSides || !c.isLicensed)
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
                        Button("Reconnect") {
                            session.connectSavedPair(pair)
                        }
                        .buttonStyle(.bordered)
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
                ForEach(EnterpriseImageCompressionMode.allCases) { mode in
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

    private var actionsAndTelemetrySection: some View {
        Section("Hardware Telemetry & Clock") {
            LabeledContent("Heartbeats Confirmed", value: "\(session.heartbeatCount)")
            LabeledContent("4-Mic Speaker Role", value: session.lastSpeakerRole)
            if let dir = session.lastAudioDirection {
                LabeledContent("Audio Direction", value: "\(dir)")
            }
            LabeledContent("R1 Ring Events", value: "\(session.ringGestureCount)")

            Button {
                session.syncClockNow()
            } label: {
                Label("Sync Glasses Clock Now", systemImage: "clock.arrow.circlepath")
            }
            .disabled(!session.isReady)
        }
    }

    private var otaSection: some View {
        Section("G2 Firmware OTA (.evenota)") {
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

            Button {
                showOtaImporter = true
            } label: {
                Label("Install .evenota Firmware Package", systemImage: "arrow.down.circle")
            }
            .disabled(!session.isReady)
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
