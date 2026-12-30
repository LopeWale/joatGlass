import Foundation
import os
import OSLog

/// In-memory log mirrored to the unified log (subsystem com.joatlabs.joatbrain, category spike).
/// Stream it from the Mac with:  log stream --device --predicate 'subsystem == "com.joatlabs.joatbrain"'
@MainActor
final class Log: ObservableObject {
    static let shared = Log()
    nonisolated static let os = Logger(subsystem: "com.joatlabs.joatbrain", category: "spike")

    @Published private(set) var lines: [String] = []
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// Documents/brain-g2.log on the phone. Pull it with
    /// `xcrun devicectl device copy from --domain-type appDataContainer
    ///  --domain-identifier com.joat.brain --source Documents/brain-g2.log ...`
    nonisolated static let fileURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("brain-g2.log")
    nonisolated private static let fileQueue = DispatchQueue(label: "com.joatlabs.joatbrain.logfile")
    nonisolated private static let fileStamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated private static func appendToFile(_ message: String) {
        fileQueue.async {
            let line = "\(fileStamp.string(from: Date())) \(message)\n"
            let fm = FileManager.default
            // Keep disk footprint tight (1 MB cap) so log I/O never stalls BLE or UI.
            if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? Int, size > 1_000_000 {
                try? fm.removeItem(at: fileURL)
            }
            if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
            // The throwing calls: the old seekToEndOfFile()/write(_:) raise
            // an Objective-C exception on a full disk, which crashes the app.
            if let h = try? FileHandle(forWritingTo: fileURL) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
                try? h.close()
            }
        }
    }

    // Free-form legacy messages can contain transcripts, names and service responses.
    // Keep call sites identifiable without forwarding their arguments to any sink.
    nonisolated static func add(_ message: String, file: String = #fileID, line: Int = #line) {
        recordMetric("\(file):\(line)")
    }

    /// Only for audited Enterprise metrics. Never pass content or identifiers here.
    nonisolated static func recordMetric(_ message: String) {
        os.info("\(message, privacy: .public)")
        appendToFile(message)
        // stderr is unbuffered: `xcrun devicectl device process launch --console`
        // streams it to the Mac over the cable, no root needed.
        FileHandle.standardError.write(Data("[brain] \(message)\n".utf8))
        Task { @MainActor in
            let line = "\(shared.stamp.string(from: Date()))  \(message)"
            shared.lines.append(line)
            if shared.lines.count > 400 { shared.lines.removeFirst(shared.lines.count - 400) }
        }
    }

    // The high-volume log rolls over at 1 MB. Preserve the onset of each
    // outage independently so hours of retries cannot erase the first loss.
    nonisolated private static let outageURL = fileURL.deletingLastPathComponent()
        .appendingPathComponent("brain-g2-outages.log")

    nonisolated static func recordOutage(_ technicalSummary: String) {
        let at = Date()
        fileQueue.async {
            let prior = (try? String(contentsOf: outageURL, encoding: .utf8)) ?? ""
            let row = fileStamp.string(from: at) + " " + technicalSummary + "\n"
            let body = prior.split(separator: "\n").suffix(63).map { String($0) + "\n" }.joined() + row
            try? Data(body.utf8).write(to: outageURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    nonisolated private static func outageSection() -> String {
        guard let rows = try? String(contentsOf: outageURL, encoding: .utf8), !rows.isEmpty else { return "" }
        return "\n=== G2 outage history (separate from the timeline above) ===\n" + rows
    }

    /// Off-main async export so opening `DiagnosticsView` never blocks `.main`.
    nonisolated static func exportShareURLAsync(fallbackLines: [String]) async -> URL {
        await withCheckedContinuation { cont in
            fileQueue.async {
                let outURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("joat-g2-diagnostics.txt")
                let diskText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                let body = !diskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? diskText
                    : (fallbackLines.joined(separator: "\n") + "\n")
                let export = body + outageSection() + sdkLogSection()
                try? Data(export.utf8).write(to: outURL, options: .atomic)
                cont.resume(returning: outURL)
            }
        }
    }

    /// EvenDevicesSDK's own entries from this launch, so page failures can be read next to the
    /// SDK's business and heartbeat diagnostics. The SDK marks these public and states it never
    /// logs payloads, page text or licenses. Its per-write `EvenHubATT` trace is debug level, which
    /// iOS does not keep; stream it live in Console.app with debug messages enabled.
    nonisolated static func sdkLogSection(maxEntries: Int = 1_500) -> String {
        var out = "\n=== EvenDevicesSDK log (this launch, notice level and above) ===\n"
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let start = store.position(date: Date().addingTimeInterval(-6 * 3600))
            let predicate = NSPredicate(format: "subsystem == %@ OR composedMessage BEGINSWITH %@",
                                        "com.evenrealities.devices", "[EvenDevicesSDK]")
            var rows: [String] = []
            for case let entry as OSLogEntryLog in try store.getEntries(at: start, matching: predicate) {
                rows.append("\(fileStamp.string(from: entry.date)) sdk \(entry.category) \(entry.composedMessage)")
                if rows.count > maxEntries { rows.removeFirst(rows.count - maxEntries) }
            }
            out += rows.isEmpty ? "(no SDK entries retained)\n" : rows.joined(separator: "\n") + "\n"
        } catch {
            out += "(SDK log unavailable: \((error as NSError).code))\n"
        }
        return out
    }

    /// Exports a `.txt` snapshot of `brain-g2.log` (and in-memory lines) so iOS Share Sheet,
    /// AirDrop, and chat file pickers never reject the `.log` extension as "Invalid Media".
    static func exportShareURL() -> URL {
        fileQueue.sync {}
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-g2-diagnostics.txt")
        let diskText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let body: String
        if !diskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body = diskText
        } else {
            body = shared.lines.joined(separator: "\n") + "\n"
        }
        try? Data((body + outageSection()).utf8).write(to: outURL, options: .atomic)
        return outURL
    }

    /// Full text snapshot for 1-tap clipboard copy in `DiagnosticsView`.
    func snapshotText() -> String {
        Self.fileQueue.sync {}
        if let disk = try? String(contentsOf: Self.fileURL, encoding: .utf8),
           !disk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Bound clipboard copy to the newest ~256 KB so paste stays instant.
            if disk.utf8.count > 262_144 {
                return String(disk.suffix(262_144))
            }
            return disk
        }
        return lines.joined(separator: "\n")
    }

    func clear() { lines.removeAll() }
}
