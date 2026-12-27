import SwiftUI

struct GlassesView: View {
    @ObservedObject var engine: EngineController
    let readiness: MacReadiness
    @State private var pairingPhone = false

    var body: some View {
        WorkspacePage(title: "Glasses", subtitle: "Your glasses connect to JOAT Brain on your iPhone, and your iPhone connects to this Mac.") {
            GroupBox("Connection") {
                VStack(spacing: 0) {
                    ServiceRow(title: "This Mac", symbol: "desktopcomputer",
                               value: readiness.isLive ? "Online" : "Not reporting",
                               detail: "Runs JOAT and your connected services", healthy: readiness.isLive)
                    Divider()
                    ServiceRow(title: "iPhone", symbol: "iphone", value: readiness.phoneValue,
                               detail: "JOAT Brain on your iPhone, linked over Tailscale",
                               healthy: readiness.phoneConnected)
                    Divider()
                    ServiceRow(title: "Messages", symbol: "message", value: readiness.messagesValue,
                               detail: readiness.messagesDetail,
                               healthy: readiness.isLive && readiness.status.phone.messages == "ready")
                }.padding(8)
            }
            WorkspaceNotice(text: "This Mac can’t see the glasses themselves. Check their connection and battery in JOAT Brain on your iPhone.")
            GroupBox("Pair iPhone") {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Link JOAT Brain on your iPhone to this Mac. Scan once; the link stays through app updates.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Show Pairing Code", systemImage: "qrcode") { pairingPhone = true }
                        .primaryGlassAction()
                        .disabled(engine.isPreview)
                    Text("Tailscale must be connected on both devices.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .sheet(isPresented: $pairingPhone) { PhonePairingSheet() }
            DisclosureGroup("Older Even app plugin") {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Only for the JOAT plugin inside the Even app. JOAT Brain doesn’t need this.")
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent("Plugin", value: readiness.isLive
                        ? (readiness.relayConnected ? "Connected" : "Not connected") : "Not reporting")
                    if readiness.isLive && !readiness.status.device.isEmpty {
                        LabeledContent("Reported device", value: readiness.status.device)
                            .textSelection(.enabled)
                    }
                    Button("Open Pairing Window", systemImage: "link.badge.plus") { engine.openPairingWindow() }
                        .disabled(engine.state != .running || engine.isTransitioning)
                    Text("Allows the intended device to pair for 120 seconds.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let notice = engine.pairingNotice {
                        WorkspaceNotice(text: notice, isError: notice.hasPrefix("Pairing stayed closed"))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
        }
    }
}
