#!/bin/zsh
# Display the Mac's existing JOAT credentials locally. Never print or persist the QR payload.
set -eu
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
exec /usr/bin/xcrun --sdk macosx swift - "$@" <<'SWIFT'
import AppKit
import CoreImage
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let root = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/JOAT")
let ts = Process()
guard let path = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    .first(where: FileManager.default.isExecutableFile(atPath:)) else { fail("Open Tailscale on this Mac first.") }
ts.executableURL = URL(fileURLWithPath: path)
ts.arguments = ["status", "--json"]
let pipe = Pipe()
ts.standardOutput = pipe
try ts.run()
let data = pipe.fileHandleForReading.readDataToEndOfFile()
ts.waitUntilExit()
guard ts.terminationStatus == 0, let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      status["BackendState"] as? String == "Running",
      let device = status["Self"] as? [String: Any], let name = device["DNSName"] as? String else {
    fail("Connect Tailscale on this Mac and try again.")
}
let host = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
guard host.hasSuffix(".ts.net") else { fail("Missing Tailscale DNS name.") }
func token(_ service: String) -> String {
    guard let value = try? String(contentsOf: root.appendingPathComponent(service + "-token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
          (16...256).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else {
        fail("Run JOAT on this Mac to set up the \(service) service.")
    }
    return value
}
let fields: [String:Any] = ["version": 1, "host": host, "agent": token("agent"),
                            "terminal": token("terminal"), "messages": token("messages")]
let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(payload, forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
guard let raw = filter.outputImage else { fail("Could not generate the Mac pairing code.") }
let padded = raw.composited(over: CIImage(color: .white).cropped(to: raw.extent.insetBy(dx: -5, dy: -5)))
let image = padded.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
let ctx = CIContext()
if CommandLine.arguments.contains("--check") {
    guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: ctx),
          let feature = detector.features(in: image).first as? CIQRCodeFeature,
          feature.messageString == String(data: payload, encoding: .utf8) else {
        fail("Pairing code failed a local read-back check.")
    }
    print("Local QR round trip passed for all three JOAT services. No code was displayed or saved.")
    exit(0)
}
guard let cg = ctx.createCGImage(image, from: image.extent) else { fail("Cannot render the pairing code.") }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let width = max(500, image.extent.width + 30), height = image.extent.height + 150
let window = NSWindow(contentRect: NSRect(x:0,y:0,width:width,height:height),
                      styleMask:[.titled,.closable], backing:.buffered, defer:false)
window.title = "JOAT • Pair iPhone"
window.isReleasedWhenClosed = false
window.backgroundColor = .white
func label(_ text: String, y: CGFloat, size: CGFloat) {
    let field = NSTextField(labelWithString:text)
    field.alignment = .center
    field.textColor = .black
    field.font = .systemFont(ofSize:size, weight:.medium)
    field.frame = NSRect(x:8,y:y,width:width-16,height:25)
    window.contentView?.addSubview(field)
}
label("JOAT Brain → Agents → Pair Mac", y:height-44, size:19)
label(host, y:height-75, size:14)
let code = NSImageView(frame: NSRect(x:(width-image.extent.width)/2,y:64,width:image.extent.width,height:image.extent.height))
code.image = NSImage(cgImage:cg, size:image.extent.size)
window.contentView?.addSubview(code)
label("Private access to this Mac. Do not share or photograph.", y:32, size:14)
label("Window closes in 2 minutes. Copies remain sensitive.", y:9, size:12)
let observer = NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification, object:window, queue:.main) { _ in
    NSApp.terminate(nil)
}
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps:true)
DispatchQueue.main.asyncAfter(deadline:.now()+120) { NSApp.terminate(nil) }
app.run()
SWIFT
