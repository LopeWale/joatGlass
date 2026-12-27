import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The private code JOAT Brain scans to link this Mac (Agents → Pair Mac).
///
/// TestFlight builds carry no credentials (2026-12-19), so this is how a phone
/// gets them: this Mac's Tailscale name, the three service tokens and, when one
/// is saved here, the Gemini key. The phone keeps them in its Keychain, so one
/// scan lasts across app updates. Never log or write the payload.
struct PhonePairingCode: Equatable, Sendable {
    let host: String
    let includesGemini: Bool
    let payload: Data

    enum Failure: LocalizedError, Equatable {
        case tailscaleMissing, tailscaleOffline, service(String), drawing

        var errorDescription: String? {
            switch self {
            case .tailscaleMissing: return "Install Tailscale on this Mac, then try again."
            case .tailscaleOffline: return "Connect Tailscale on this Mac, then try again."
            case .service(let name): return "The \(name) service has no key yet. Start the engine once, then try again."
            case .drawing: return "The pairing code could not be drawn. Try again."
            }
        }
    }

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/JOAT")
    }

    static func make(host rawHost: String, directory: URL = defaultDirectory) throws -> Self {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard host.hasSuffix(".ts.net"), host.components(separatedBy: ".").count >= 4 else {
            throw Failure.tailscaleOffline
        }
        func token(_ file: String, _ name: String) throws -> String {
            guard let value = secret(directory.appendingPathComponent(file)) else { throw Failure.service(name) }
            return value
        }
        var fields: [String: Any] = [
            "version": 1,
            "host": host,
            "agent": try token("agent-token", "assistant"),
            "terminal": try token("terminal-token", "Agent Terminal"),
            "messages": try token("messages-token", "Messages"),
        ]
        let gemini = privateSecret(directory.appendingPathComponent("gemini-api-key"))
        // Phones that predate this field ignore it and still link the Mac.
        fields["gemini"] = gemini
        return Self(host: host, includesGemini: gemini != nil,
                    payload: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
    }

    /// The same limits the phone enforces, so a code it would refuse is never shown.
    private static func secret(_ url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'").union(.whitespacesAndNewlines))
        guard (16...256).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return value
    }

    /// The Gemini key is typed in by hand; like the engine and build_ios.sh,
    /// use only a regular file no other account on this Mac can read.
    private static func privateSecret(_ url: URL) -> String? {
        guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular,
              let mode = info[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else { return nil }
        return secret(url)
    }

    static func load() async throws -> Self {
        try await Task.detached(priority: .userInitiated) { try make(host: try tailscaleHost()) }.value
    }

    private static func tailscaleHost() throws -> String {
        let candidates = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                          "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Failure.tailscaleMissing
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["status", "--json"]
        // The binary inside Tailscale.app opens its window unless told it is the CLI.
        process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.tailscaleOffline }
        let pid = process.processIdentifier
        let timeout = DispatchWorkItem { kill(pid, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        timeout.cancel()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let host = host(fromStatus: data) else { throw Failure.tailscaleOffline }
        return host
    }

    static func host(fromStatus data: Data) -> String? {
        guard let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              status["BackendState"] as? String == "Running",
              let device = status["Self"] as? [String: Any] else { return nil }
        return device["DNSName"] as? String
    }

    /// One pixel per module with a quiet border; the view scales it up sharply.
    func image() throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = payload
        filter.correctionLevel = "M"
        guard let code = filter.outputImage else { throw Failure.drawing }
        let framed = code.composited(over: CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -4, dy: -4)))
        guard let image = CIContext().createCGImage(framed, from: framed.extent) else { throw Failure.drawing }
        return image
    }
}

/// The code appears only when asked for and goes away by itself.
struct PhonePairingSheet: View {
    static let visibleSeconds: TimeInterval = 120

    enum Phase {
        case loading, failed(String), ready(PhonePairingCode, CGImage, until: Date)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase
    @State private var attempt = 0
    private let load: () async throws -> PhonePairingCode

    init(phase: Phase = .loading, load: @escaping () async throws -> PhonePairingCode = PhonePairingCode.load) {
        _phase = State(initialValue: phase)
        self.load = load
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair your iPhone").font(.title2.weight(.semibold))
            switch phase {
            case .loading:
                ProgressView("Checking Tailscale…").frame(width: 300, height: 300)
            case .failed(let message):
                VStack(spacing: 14) {
                    WorkspaceNotice(text: message, isError: true)
                    Button("Try Again") { phase = .loading; attempt += 1 }.primaryGlassAction()
                }.frame(width: 300, height: 300)
            case .ready(let code, let image, let until):
                Text("In JOAT Brain on your iPhone, open Agents → Pair Mac and scan this code.")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable()
                    // Whole points per module keep every edge sharp.
                    .frame(width: side(of: image), height: side(of: image))
                    .clipShape(.rect(cornerRadius: 10))
                    .accessibilityElement()
                    .accessibilityLabel("Pairing code for \(code.host)")
                VStack(spacing: 4) {
                    Text(code.host).font(.headline).textSelection(.enabled)
                    Text("Check that your iPhone shows this same name.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(code.includesGemini
                     ? "Links Messages, Agent Terminal, the Mac assistant and your Gemini key."
                     : "Links Messages, Agent Terminal and the Mac assistant. No usable Gemini key is saved on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 4) {
                    Text("This code gives access to this Mac. Don’t share or photograph it.")
                    HStack(spacing: 4) {
                        Text("Closes in")
                        Text(timerInterval: Date.now...max(until, .now), countsDown: true).monospacedDigit()
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(28)
        .frame(width: 440)
        .task(id: attempt) { await show() }
    }

    private func side(of image: CGImage) -> CGFloat {
        CGFloat(image.width * max(3, 300 / image.width))
    }

    private func show() async {
        guard case .loading = phase else { return }
        do {
            let code = try await load()
            let image = try code.image()
            phase = .ready(code, image, until: .now.addingTimeInterval(Self.visibleSeconds))
            try await Task.sleep(for: .seconds(Self.visibleSeconds))
            dismiss()
        } catch is CancellationError {
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}
