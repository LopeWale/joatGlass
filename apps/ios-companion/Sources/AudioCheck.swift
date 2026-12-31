import Foundation
import Darwin

/// What the glasses' mic actually sent while a note recorded.
///
/// 2026-11-12: a chapter read aloud by the car's speakers reached the note
/// with whole stretches missing (42% of the words), while the wearer's own
/// voice comes through whole. Even says the G2's four mics "isolate the
/// wearer's voice from background noise", so the glasses may cut the car's
/// audio before JOAT ever gets it. This shows it rather than guesses it:
/// - once a second while a note records, the log gets how many frames came
///   and how loud they were (RMS and peak, dBFS): if the level drops while
///   the car is still reading, the glasses cut it; if the level holds and no
///   words come, the speech engine missed them;
/// - with "Save note audio" on (Diagnostics), the audio itself is kept as a
///   WAV per note, to listen to and to run through the speech engine again.
/// Called on the main queue.
final class AudioCheck {
    static var keepAudio: Bool { JOATSettings.keepNoteAudioEnabled() }
    var onFileOpened: ((_ noteId: String, _ fileName: String) -> Void)?

    /// Documents/Note audio: the saved WAVs (16 kHz, 16-bit, mono).
    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Note audio", isDirectory: true)
    }
    private let directory: URL
    init(directory: URL = AudioCheck.folder) { self.directory = directory }

    private var windowStart: Date?
    private var frames = 0
    private var samples = 0
    private var sumSquares: Double = 0
    private var peak: Int32 = 0
    private var quiet = 0

    private let fileQueue = DispatchQueue(label: "com.joatlabs.joatbrain.audiocheck")
    private var file: FileHandle?
    private var fileNote: String?
    private var recordingURL: URL?
    private static let checkpointBytes = 16_000 * MemoryLayout<Int16>.size
    private var queuedBytes = 0

    /// One frame of glasses audio, on the main queue. `note`: the open note
    /// while its lane records, else nil.
    func frame(_ pcm: [Int16], note: String?) {
        guard let note else {
            flush(now: Date(), final: true)
            return
        }
        let now = Date()
        if windowStart == nil { windowStart = now }
        frames += 1
        samples += pcm.count
        var sum: Double = 0
        var top: Int32 = 0
        for s in pcm {
            let v = Double(s)
            sum += v * v
            top = max(top, abs(Int32(s)))
        }
        sumSquares += sum
        peak = max(peak, top)
        // A frame under -60 dBFS RMS: as good as silence.
        if pcm.isEmpty || sqrt(sum / Double(pcm.count)) < 32.8 { quiet += 1 }
        if let start = windowStart, now.timeIntervalSince(start) >= 1 { flush(now: now, final: false) }
        if Self.keepAudio { write(pcm, note: note) }
    }

    /// The note's lane closed (pause, stop, a hold let go): the last part
    /// of the second goes to the log, and the WAV's header is brought up to date.
    func laneClosed() {
        flush(now: Date(), final: true)
        finishFile(close: false)
    }

    /// The note was saved or discarded.
    func noteEnded(discarding noteID: String? = nil, preserving names: Set<String> = []) {
        flush(now: Date(), final: true)
        // Delete only a file actually opened by this recorder for this note.
        // Stored names may describe prior takes, shared files or legacy paths.
        let owned = noteID != nil && noteID == fileNote ? recordingURL : nil
        finishFile(close: true)
        guard let owned, !names.contains(owned.lastPathComponent.lowercased()),
              owned.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              owned.pathExtension == "wav" else { return }
        fileQueue.async {
            do {
                let values = try owned.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { return }
                try FileManager.default.removeItem(at: owned)
            } catch {
                Log.add("quicknotes audio: discarded recording cleanup failed")
            }
        }
    }

    private func flush(now: Date, final: Bool) {
        guard let start = windowStart, frames > 0 else { windowStart = nil; return }
        let rms = samples > 0 ? sqrt(sumSquares / Double(samples)) : 0
        let line = String(format: "quicknotes audio %.1f s: %d frames, %.1f s of sound, rms %@ dBFS, peak %@ dBFS%@",
                          now.timeIntervalSince(start), frames, Double(samples) / 16_000,
                          Self.db(rms), Self.db(Double(peak)),
                          quiet > 0 ? ", \(quiet) silent frame\(quiet == 1 ? "" : "s")" : "")
        Log.add(line + (final ? " (lane closed)" : ""))
        windowStart = final ? nil : now
        frames = 0; samples = 0; sumSquares = 0; peak = 0; quiet = 0
    }

    private static func db(_ amplitude: Double) -> String {
        amplitude <= 0 ? "-inf" : String(format: "%.0f", 20 * log10(amplitude / 32_768))
    }

    // MARK: The WAV

    private func write(_ pcm: [Int16], note: String) {
        guard !pcm.isEmpty else { return }
        if fileNote != note { finishFile(close: true); open(note: note) }
        guard let file else { return }
        let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }   // little-endian on iPhone
        // Keep a playable prefix even if iOS kills JOAT before Pause or Save.
        // Count only for scheduling. Header lengths come from the open file.
        let before = queuedBytes
        queuedBytes += data.count
        let checkpoint = before == 0 || before / Self.checkpointBytes != queuedBytes / Self.checkpointBytes
        fileQueue.async {
            do {
                try file.write(contentsOf: data)
                if checkpoint { Self.checkpoint(file) }
            } catch {
                Log.add("quicknotes audio: PCM write failed")
            }
        }
    }

    private func open(note: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        let prefix = String(note.prefix(6).filter { $0.isLetter || $0.isNumber })
        let url = directory.appendingPathComponent("Note-\(f.string(from: Date()))-\(prefix)-\(UUID().uuidString).wav")
        guard fm.createFile(atPath: url.path, contents: Self.header(dataBytes: 0)) else { return }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        file = h
        fileNote = note
        recordingURL = url
        queuedBytes = 0
        Log.add("quicknotes audio: saving to \(url.lastPathComponent)")
        onFileOpened?(note, url.lastPathComponent)
    }

    /// Only the current writer's descriptor is touched, never a path from a
    /// saved note. Positional writes leave subsequent frames at the end.
    private static func checkpoint(_ file: FileHandle) {
        guard let end = try? file.seekToEnd(), end >= 44, end - 44 <= UInt32.max - 36 else {
            Log.add("quicknotes audio: invalid WAV length")
            return
        }
        let bytes = Int(end - 44)
        let data = header(dataBytes: bytes - bytes % 2)
        let written = data.withUnsafeBytes { buffer in
            Darwin.pwrite(file.fileDescriptor, buffer.baseAddress, buffer.count, 0)
        }
        if written != data.count { Log.add("quicknotes audio: WAV checkpoint failed") }
    }

    private func finishFile(close: Bool) {
        guard let h = file else { return }
        fileQueue.async {
            Self.checkpoint(h)
            if close { try? h.close() }
        }
        if close {
            file = nil
            fileNote = nil
            recordingURL = nil
            queuedBytes = 0
        }
    }

    /// A 44-byte WAV header: PCM, 16 kHz, 16-bit, mono.
    static func header(dataBytes: Int) -> Data {
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }

    /// Resolves linked WAV files for `note` inside `folder`: explicit `note.audioFiles`
    /// first, or legacy timestamp fallback `[note.created - 5s, note.updated + 15s]`
    /// sorted chronologically oldest-first when `note.audioFiles == nil`.
    static func matchingAudioURLs(
        for note: QuickNotes.VoiceNote,
        folder: URL = AudioCheck.folder
    ) -> [URL] {
        let fm = FileManager.default
        if let explicit = note.audioFiles {
            return explicit.compactMap { fileName -> URL? in
                let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let candidate = folder.appendingPathComponent(trimmed)
                return fm.fileExists(atPath: candidate.path) ? candidate : nil
            }
        }

        // A notebook page can span months. A time match alone is never ownership of its audio.
        guard note.page != true else { return [] }
        let windowStart = note.created.addingTimeInterval(-5)
        let windowEnd = note.updated.addingTimeInterval(15)
        guard windowEnd >= windowStart else { return [] }

        let urls = (try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.creationDateKey]
        )) ?? []

        var matched: [(url: URL, date: Date)] = []
        for url in urls where url.pathExtension.lowercased() == "wav" {
            let name = url.lastPathComponent
            guard name.hasPrefix("Note") else { continue }
            // Current files carry the owning note prefix after the timestamp.
            if name.hasPrefix("Note-"), name.count > 31 {
                let suffix = name.dropFirst(24)
                if suffix.hasPrefix("-") && !suffix.dropFirst().hasPrefix(String(note.id.prefix(6))) { continue }
            }
            let attrDate = ((try? fm.attributesOfItem(atPath: url.path))?[.creationDate] as? Date)
                ?? (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let attrDate, attrDate >= windowStart && attrDate <= windowEnd {
                matched.append((url, attrDate))
            } else if let parsedDate = parseFilenameTimestamp(name),
                      parsedDate >= windowStart && parsedDate <= windowEnd {
                matched.append((url, parsedDate))
            }
        }

        matched.sort { a, b in
            if a.date != b.date { return a.date < b.date }
            return a.url.lastPathComponent < b.url.lastPathComponent
        }
        return matched.map(\.url)
    }

    private static func parseFilenameTimestamp(_ fileName: String) -> Date? {
        let stem = (fileName as NSString).deletingPathExtension
        let candidates: [(prefix: String, format: String)] = [
            ("Note ", "yyyy-MM-dd HH.mm.ss"),
            ("Note_", "yyyy-MM-dd_HH.mm.ss"),
            ("Note-", "yyyy-MM-dd_HH.mm.ss"),
        ]
        for (prefix, format) in candidates where stem.hasPrefix(prefix) {
            let rest = String(stem.dropFirst(prefix.count))
            let stampSlice = String(rest.prefix(19))
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = format
            if let d = f.date(from: stampSlice) {
                return d
            }
        }
        return nil
    }

    /// The saved WAVs, newest first.
    static func saved() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
