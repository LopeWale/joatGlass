import Foundation
import Security
import SwiftUI
import VisionKit
import AVFoundation

/// The only persistent copy of an imported pairing is one device-local Keychain item.
/// Derive all routes from one validated host. A QR cannot supply arbitrary URLs.
struct MacPairing: Codable, Equatable {
    let version: Int
    let host: String
    let messages: String
    let terminal: String
    let agent: String
    /// Only in the scanned code, and only when the Mac has a key. It is kept
    /// with the phone's other AI keys, never in the Mac pairing record.
    var gemini: String? = nil

    enum Failure: LocalizedError, Equatable {
        case invalid, storage, unreachable(String), refused(String), unexpected(String)
        var errorDescription: String? {
            switch self {
            case .invalid: return "Invalid JOAT pairing code. On your Mac, open JOAT → Glasses → Show Pairing Code."
            case .storage: return "Could not save the Mac connection in Keychain. Unlock this iPhone and retry."
            case .unreachable(let name): return "\(name) is unreachable. Check Tailscale on both devices and JOAT on the Mac."
            case .refused(let name): return "\(name) refused the connection. Generate a fresh code on your Mac."
            case .unexpected(let name): return "\(name) returned an unexpected response. Check the Mac app and Tailscale Serve."
            }
        }
    }

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 2048, let p = try? JSONDecoder().decode(Self.self, from: data),
              p.version == 1, p.host.utf8.count <= 253, p.host.hasSuffix(".ts.net"),
              p.host.components(separatedBy: ".").count >= 4,
              p.host.components(separatedBy: ".").allSatisfy({
                  (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                      && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              ([p.messages, p.terminal, p.agent] + [p.gemini].compactMap { $0 }).allSatisfy({
                  (16...256).contains($0.utf8.count) && $0.utf8.allSatisfy { (33...126).contains($0) }
              }) else { throw Failure.invalid }
        return p
    }

    var messagesConfig: MacMessages.Config { .init(url: "https://\(host)/messages", token: messages) }
    var terminalConfig: MacTerminal.Config { .init(url: "https://\(host)/terminal", token: terminal) }
    var agentConfig: MacLink.Config { .init(url: "https://\(host)/agent/v1/chat/completions", token: agent) }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.joat.brain.mac-pair",
         kSecAttrAccount as String: "home"]
    }
    static func load() -> Self? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? parse(data)
    }
    var macRecord: Self {
        var record = self
        record.gemini = nil
        return record
    }
    func save() throws {
        let values: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(macRecord)
        ]
        let query = Self.query
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.storage }
    }

    /// No writes to Messages or agents. A baseline poll reads no conversation bodies.
    func verify(using session: URLSession) async throws {
        for (name, path, token) in [("Messages", "/messages/v1/events", messages),
                                    ("Agent Terminal", "/terminal/v1/state", terminal)] {
            guard let url = URL(string: "https://\(host)\(path)") else { throw Failure.invalid }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data: Data
            let response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch { throw Failure.unreachable(name) }
            let code = (response as? HTTPURLResponse)?.statusCode
            if code == 401 || code == 403 { throw Failure.refused(name) }
            guard code == 200, response.url == url,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  path.hasSuffix("/events") ? obj["after"] is Int && obj["texts"] is [Any]
                      : obj["ok"] as? Bool == true && obj["agents"] is [Any] else {
                throw Failure.unexpected(name)
            }
        }
    }
}

private final class PairingSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct MacPairingSection: View {
    @ObservedObject var model: MacTerminal
    @State private var scanning = false
    @State private var candidate: MacPairing?
    @State private var verifying = false
    @State private var confirming = false
    @State private var result: String?

    var body: some View {
        Section {
            Button {
                Task {
                    guard DataScannerViewController.isSupported,
                          await AVCaptureDevice.requestAccess(for: .video),
                          DataScannerViewController.isAvailable else {
                        result = "Allow camera access for JOAT Brain in Settings and try again."
                        return
                    }
                    result = nil
                    scanning = true
                }
            } label: {
                Label(verifying ? "Checking Mac…" : "Pair Mac", systemImage: "qrcode.viewfinder")
            }.disabled(verifying || model.isPerformingAction)
            if let result { Text(result).font(.footnote) }
        } footer: {
            Text("Connect Tailscale on both devices. On your Mac, open JOAT → Glasses → Show Pairing Code, then scan it here. This links Messages, Agent Terminal, the Mac assistant and the Mac's Gemini key. You only need to do this once.")
        }
        .sheet(isPresented: $scanning, onDismiss: { confirming = candidate != nil }) {
            NavigationStack {
                MacCodeReader { value in
                    scanning = false
                    guard let value, let pair = try? MacPairing.parse(Data(value.utf8)) else {
                        result = MacPairing.Failure.invalid.localizedDescription
                        return
                    }
                    candidate = pair
                }
                .navigationTitle("Scan Mac code")
                .toolbar { Button("Cancel") { scanning = false } }
            }
        }
        .alert("Trust this Mac?", isPresented: $confirming, presenting: candidate) { pair in
            Button("Pair") { candidate = nil; Task { await pairMac(pair) } }
            Button("Cancel", role: .cancel) { candidate = nil }
        } message: { pair in
            Text("Verify \(pair.host) matches the name on your Mac. This Mac can handle your messages, agent commands and shared connectors.\(pair.gemini == nil ? "" : " Its Gemini key will be saved on this iPhone, replacing any key already here.")")
        }
    }

    @MainActor private func pairMac(_ pair: MacPairing) async {
        guard !verifying else { return }
        verifying = true
        defer { verifying = false }
        let session = URLSession(configuration: .ephemeral, delegate: PairingSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            try await pair.verify(using: session)
            try Task.checkCancellation()
            try pair.save()
            let brain = JOATRuntime.shared.brain
            brain?.macLink.usePairing(pair)
            brain?.macMessages.usePairing(pair)
            model.reloadConfig()
            let gemini = pair.gemini.map { OnPhoneAI.shared.setGeminiKey($0) }
            result = "Verified Messages and Agent Terminal on \(pair.host)."
                + (gemini.map { $0 ? " Gemini key saved." : " The Gemini key could not be saved; scan again or add it in Home." } ?? "")
            await model.fetchState()
        } catch { result = error.localizedDescription }
    }
}

private struct MacCodeReader: UIViewControllerRepresentable {
    let receive: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(receive) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false)
        scanner.delegate = context.coordinator
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            do { try scanner.startScanning() } catch { coordinator.finish(nil) }
        }
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var handler: ((String?) -> Void)?
        init(_ receive: @escaping (String?) -> Void) { handler = receive }
        func finish(_ value: String?) {
            let callback = handler
            handler = nil
            callback?(value)
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                if let value = barcode.payloadStringValue { scanner.stopScanning(); finish(value); return }
            }
        }
    }
}
