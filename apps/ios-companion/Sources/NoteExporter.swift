import SwiftUI
import UIKit
import AVFoundation
import PencilKit
import CoreText

// MARK: - Shared One-Tap Clipboard & Confirmation Banner (`NoteClipboard`)

protocol NotePasteboardWriting: AnyObject {
    var string: String? { get set }
}

extension UIPasteboard: NotePasteboardWriting {}

@MainActor
enum NoteClipboard {
    @discardableResult
    static func copy(
        _ text: String,
        label: String,
        pasteboard: any NotePasteboardWriting = UIPasteboard.general
    ) -> String {
        pasteboard.string = text
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return "Copied \(label)"
    }
}

struct CopiedToastBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(JoatTheme.accent)
            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(JoatTheme.accent.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }
}

struct ExportShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ExportActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Read-only selectable `UITextView` used for long transcripts (`> 4,000` characters)
/// so native iOS text selection handles span paragraphs smoothly without SwiftUI `Text` lag.
struct SelectableTranscriptTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.font = .preferredFont(forTextStyle: .body)
        tv.adjustsFontForContentSizeCategory = true
        tv.textColor = .label
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let targetWidth = proposal.width ?? 320
        guard targetWidth > 0 else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fit.height))
    }
}

// MARK: - Multi-Format Export (`NoteExportFormat` & `NoteExporter`)

enum NoteExportFormat: String, CaseIterable, Identifiable {
    case markdown = "md"
    case plainText = "txt"
    case pdf = "pdf"
    case wav = "wav"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .markdown: return "Export Markdown (.md)"
        case .plainText: return "Export Plain Text (.txt)"
        case .pdf: return "Export PDF (.pdf)"
        case .wav: return "Export Audio (.wav)"
        }
    }

    var icon: String {
        switch self {
        case .markdown: return "doc.richtext"
        case .plainText: return "doc.plaintext"
        case .pdf: return "doc.fill"
        case .wav: return "waveform"
        }
    }
}

enum NoteExporter {
    enum ExportError: LocalizedError {
        case unsupportedFormat(NoteExportFormat)
        case noValidAudioSegments
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let fmt):
                return "Export format .\(fmt.rawValue) is not available for this note."
            case .noValidAudioSegments:
                return "No valid 16 kHz WAV audio segments were found for this note."
            case .writeFailed(let detail):
                return "Could not write export file: \(detail)"
            }
        }
    }

    static var exportDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("JOATExports", isDirectory: true)
    }

    static func sanitizeFilename(_ title: String, date: Date = Date(), ext: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        let components = title
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
            .replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-._ "))

        let stem = components.isEmpty ? "Note" : String(components.prefix(64))
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        let dateStamp = df.string(from: date)
        let cleanExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return "\(stem)-\(dateStamp).\(cleanExt)"
    }

    private static func timestampLine(for date: Date) -> String {
        let iso = ISO8601DateFormatter()
        return "\(date.formatted(date: .abbreviated, time: .shortened)) (\(iso.string(from: date)))"
    }

    // MARK: Voice Note & 2D Notebook Page Formatting

    // Never export superseded model output or repeat the page body as its own transcript.
    private static func exportSnapshot(_ original: QuickNotes.VoiceNote) -> QuickNotes.VoiceNote {
        var note = original
        if note.summaryStale == true || note.needsOCR == true {
            note.summary = nil
            note.todos = []
            note.keyPoints = []
        }
        if note.page == true {
            let page = QuickNotes.pageParagraphs(typed: note.typed ?? "", handwriting: note.handwriting)
            if note.paragraphs == page { note.paragraphs = [] }
            if note.needsOCR == true { note.handwriting = nil }
        }
        return note
    }

    static func markdown(for original: QuickNotes.VoiceNote, includeCues: Bool) -> String {
        let voiceNote = exportSnapshot(original)
        let title = voiceNote.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "Untitled" : title
        var lines: [String] = [
            "# \(displayTitle)",
            "",
            "_Created: \(timestampLine(for: voiceNote.created))_"
        ]

        if let summary = voiceNote.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines += ["", "## Overview", "", summary]
        }
        if !voiceNote.keyPoints.isEmpty {
            lines += ["", "## Key Points", ""]
            for pt in voiceNote.keyPoints {
                lines.append("- \(pt)")
            }
        }
        if !voiceNote.todos.isEmpty {
            lines += ["", "## Action Items", ""]
            for todo in voiceNote.todos {
                lines.append("- [ ] \(todo)")
            }
        }
        if includeCues, let cues = voiceNote.cues, !cues.isEmpty {
            lines += ["", "## AI Cues", ""]
            for cue in cues {
                lines.append("- \(cue)")
            }
        }
        if voiceNote.page == true {
            if let typed = voiceNote.typed, !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines += ["", "## Typed Notes", "", typed]
            }
            if let hw = voiceNote.handwriting?.trimmingCharacters(in: .whitespacesAndNewlines), !hw.isEmpty {
                lines += ["", "## Handwriting (OCR)", "", hw]
            }
        }
        let paragraphs = voiceNote.paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if voiceNote.page != true || !paragraphs.isEmpty {
            lines += ["", "## Transcript", ""]
            if paragraphs.isEmpty {
                lines.append("_(No transcript text)_")
            } else {
                lines.append(paragraphs.joined(separator: "\n\n"))
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    static func plainText(for original: QuickNotes.VoiceNote, includeCues: Bool) -> String {
        let voiceNote = exportSnapshot(original)
        let title = voiceNote.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "Untitled" : title
        var lines: [String] = [
            displayTitle,
            "Created: \(timestampLine(for: voiceNote.created))"
        ]

        if let summary = voiceNote.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines += ["", "OVERVIEW", summary]
        }
        if !voiceNote.keyPoints.isEmpty {
            lines += ["", "KEY POINTS"]
            for pt in voiceNote.keyPoints {
                lines.append("• \(pt)")
            }
        }
        if !voiceNote.todos.isEmpty {
            lines += ["", "ACTION ITEMS"]
            for todo in voiceNote.todos {
                lines.append("□ \(todo)")
            }
        }
        if includeCues, let cues = voiceNote.cues, !cues.isEmpty {
            lines += ["", "AI CUES"]
            for cue in cues {
                lines.append("• \(cue)")
            }
        }
        if voiceNote.page == true {
            if let typed = voiceNote.typed, !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines += ["", "TYPED NOTES", typed]
            }
            if let hw = voiceNote.handwriting?.trimmingCharacters(in: .whitespacesAndNewlines), !hw.isEmpty {
                lines += ["", "HANDWRITING (OCR)", hw]
            }
        }
        let paragraphs = voiceNote.paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if voiceNote.page != true || !paragraphs.isEmpty {
            lines += ["", "TRANSCRIPT"]
            if paragraphs.isEmpty {
                lines.append("(No transcript text)")
            } else {
                lines.append(paragraphs.joined(separator: "\n\n"))
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Text Note & Prep Note Formatting

    static func markdown(for textNote: QuickNotes.TextNote) -> String {
        let title = firstLineTitle(from: textNote.text, fallback: "Quick Text Note")
        var lines: [String] = [
            "# \(title)",
            "",
            "_Created: \(timestampLine(for: textNote.created))_"
        ]
        if let summary = textNote.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines += ["", "## Overview", "", summary]
        }
        lines += ["", "## Note", "", textNote.text]
        return lines.joined(separator: "\n") + "\n"
    }

    static func plainText(for textNote: QuickNotes.TextNote) -> String {
        let title = firstLineTitle(from: textNote.text, fallback: "Quick Text Note")
        var lines: [String] = [
            title,
            "Created: \(timestampLine(for: textNote.created))"
        ]
        if let summary = textNote.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines += ["", "OVERVIEW", summary]
        }
        lines += ["", "NOTE", textNote.text]
        return lines.joined(separator: "\n") + "\n"
    }

    static func markdown(for prepNote: Prep.Note) -> String {
        let displayTitle = prepNote.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Prep Note"
            : prepNote.title
        var lines: [String] = [
            "# \(displayTitle)",
            "",
            "_Updated: \(timestampLine(for: prepNote.updated))_"
        ]
        if !prepNote.points.isEmpty {
            lines += ["", "## Talking Points", ""]
            for pt in prepNote.points {
                lines.append("- \(pt)")
            }
        }
        if !prepNote.items.isEmpty {
            lines += ["", "## Source Material", ""]
            for item in prepNote.items {
                lines += ["### \(item.title) (\(item.source))", "", item.text, ""]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func plainText(for prepNote: Prep.Note) -> String {
        let displayTitle = prepNote.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Prep Note"
            : prepNote.title
        var lines: [String] = [
            displayTitle,
            "Updated: \(timestampLine(for: prepNote.updated))"
        ]
        if !prepNote.points.isEmpty {
            lines += ["", "TALKING POINTS"]
            for pt in prepNote.points {
                lines.append("• \(pt)")
            }
        }
        if !prepNote.items.isEmpty {
            lines += ["", "SOURCE MATERIAL"]
            for item in prepNote.items {
                lines += ["\(item.title) (\(item.source))", item.text, ""]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func firstLineTitle(from text: String, fallback: String) -> String {
        let first = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        return first.isEmpty ? fallback : String(first.prefix(48))
    }

    // MARK: File Export Entry Points

    static func exportVoiceNote(
        _ original: QuickNotes.VoiceNote,
        format: NoteExportFormat,
        includeCues: Bool = true,
        audioFolder: URL = AudioCheck.folder,
        pageSnapshot: (drawing: PKDrawing, layout: CanvasPageLayout)? = nil
    ) throws -> URL {
        let destination = exportDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let note = exportSnapshot(original)
        let title = note.title.isEmpty ? "Voice-Note" : note.title

        switch format {
        case .markdown:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "md"))
            try writeUTF8(markdown(for: note, includeCues: includeCues), to: outURL)
            return outURL

        case .plainText:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "txt"))
            try writeUTF8(plainText(for: note, includeCues: includeCues), to: outURL)
            return outURL

        case .pdf:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "pdf"))
            if note.page == true {
                let pdfData = render2DNotebookPagePDF(note: note, snapshot: pageSnapshot)
                guard !pdfData.isEmpty else { throw ExportError.writeFailed("The notebook PDF is empty.") }
                try pdfData.write(to: outURL, options: .atomic)
            } else {
                let pdfData = renderPaginatedLetterPDF(
                    title: note.title.isEmpty ? "Untitled" : note.title,
                    subtitle: timestampLine(for: note.created),
                    bodyText: plainTextBodyForLetterPDF(voiceNote: note, includeCues: includeCues)
                )
                try pdfData.write(to: outURL, options: .atomic)
            }
            return outURL

        case .wav:
            let urls = AudioCheck.matchingAudioURLs(for: note, folder: audioFolder)
            return try exportConcatenatedWAV(from: urls, title: title, date: note.created)
        }
    }

    static func exportTextNote(_ note: QuickNotes.TextNote, format: NoteExportFormat) throws -> URL {
        let destination = exportDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let title = firstLineTitle(from: note.text, fallback: "Text-Note")
        switch format {
        case .markdown:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "md"))
            try writeUTF8(markdown(for: note), to: outURL)
            return outURL

        case .plainText:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "txt"))
            try writeUTF8(plainText(for: note), to: outURL)
            return outURL

        case .pdf:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.created, ext: "pdf"))
            var sections: [String] = []
            if let summary = note.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                sections.append("OVERVIEW\n\(summary)")
            }
            sections.append(note.text)
            let pdfData = renderPaginatedLetterPDF(
                title: title,
                subtitle: timestampLine(for: note.created),
                bodyText: sections.joined(separator: "\n\n")
            )
            try pdfData.write(to: outURL, options: .atomic)
            return outURL

        case .wav:
            throw ExportError.unsupportedFormat(.wav)
        }
    }

    static func exportPrepNote(_ note: Prep.Note, format: NoteExportFormat) throws -> URL {
        let destination = exportDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let title = note.title.isEmpty ? "Prep-Note" : note.title
        switch format {
        case .markdown:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.updated, ext: "md"))
            try writeUTF8(markdown(for: note), to: outURL)
            return outURL

        case .plainText:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.updated, ext: "txt"))
            try writeUTF8(plainText(for: note), to: outURL)
            return outURL

        case .pdf:
            let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: note.updated, ext: "pdf"))
            var sections: [String] = []
            if !note.points.isEmpty {
                sections.append("TALKING POINTS\n" + note.points.map { "• \($0)" }.joined(separator: "\n"))
            }
            for item in note.items {
                sections.append("\(item.title) (\(item.source))\n\(item.text)")
            }
            let pdfData = renderPaginatedLetterPDF(
                title: title,
                subtitle: timestampLine(for: note.updated),
                bodyText: sections.joined(separator: "\n\n")
            )
            try pdfData.write(to: outURL, options: .atomic)
            return outURL

        case .wav:
            throw ExportError.unsupportedFormat(.wav)
        }
    }

    /// Concatenates 16 kHz s16le mono WAV segment files under a single valid 44-byte RIFF `WAVE`
    /// header, resiliently skipping any missing or `< 44`-byte truncated segment files.
    static func exportConcatenatedWAV(from urls: [URL], title: String, date: Date = Date()) throws -> URL {
        let destination = exportDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        var combinedPCM = Data()
        var validSegments = 0
        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path),
                  let raw = try? Data(contentsOf: url),
                  raw.count >= 46,
                  raw.prefix(44) == AudioCheck.header(dataBytes: raw.count - 44) else {
                continue
            }
            validSegments += 1
            let alignedEnd = 44 + ((raw.count - 44) & ~1)
            if alignedEnd > 44 {
                combinedPCM.append(raw.subdata(in: 44..<alignedEnd))
            }
        }

        guard validSegments > 0 else {
            throw ExportError.noValidAudioSegments
        }

        var output = AudioCheck.header(dataBytes: combinedPCM.count)
        output.append(combinedPCM)

        let outURL = destination.appendingPathComponent(sanitizeFilename(title, date: date, ext: "wav"))
        do {
            try output.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            throw ExportError.writeFailed(error.localizedDescription)
        }
    }

    private static func writeUTF8(_ string: String, to url: URL) throws {
        guard let data = string.data(using: .utf8) else {
            throw ExportError.writeFailed("UTF-8 encoding failed")
        }
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Paginated US Letter (`612 × 792 pt`) & 2D Vector Canvas PDF Renderers

    private static func plainTextBodyForLetterPDF(voiceNote: QuickNotes.VoiceNote, includeCues: Bool) -> String {
        var sections: [String] = []
        if let summary = voiceNote.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            sections.append("OVERVIEW\n\(summary)")
        }
        if !voiceNote.keyPoints.isEmpty {
            sections.append("KEY POINTS\n" + voiceNote.keyPoints.map { "• \($0)" }.joined(separator: "\n"))
        }
        if !voiceNote.todos.isEmpty {
            sections.append("ACTION ITEMS\n" + voiceNote.todos.map { "□ \($0)" }.joined(separator: "\n"))
        }
        if includeCues, let cues = voiceNote.cues, !cues.isEmpty {
            sections.append("AI CUES\n" + cues.map { "• \($0)" }.joined(separator: "\n"))
        }
        let paragraphs = voiceNote.paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !paragraphs.isEmpty {
            sections.append("TRANSCRIPT\n" + paragraphs.joined(separator: "\n\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    private static func renderPaginatedLetterPDF(title: String, subtitle: String, bodyText: String) -> Data {
        let letterBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let margin: CGFloat = 48

        let fullAttr = NSMutableAttributedString()
        let titlePara = NSMutableParagraphStyle()
        titlePara.paragraphSpacing = 6
        fullAttr.append(NSAttributedString(
            string: title + "\n",
            attributes: [
                .font: UIFont.systemFont(ofSize: 20, weight: .bold),
                .foregroundColor: UIColor.black,
                .paragraphStyle: titlePara,
            ]
        ))

        let subPara = NSMutableParagraphStyle()
        subPara.paragraphSpacing = 16
        fullAttr.append(NSAttributedString(
            string: subtitle + "\n",
            attributes: [
                .font: UIFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: UIColor.darkGray,
                .paragraphStyle: subPara,
            ]
        ))

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = 3
        bodyPara.paragraphSpacing = 8
        fullAttr.append(NSAttributedString(
            string: bodyText.isEmpty ? "(Empty)" : bodyText,
            attributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: UIColor(white: 0.12, alpha: 1.0),
                .paragraphStyle: bodyPara,
            ]
        ))

        let framesetter = CTFramesetterCreateWithAttributedString(fullAttr as CFAttributedString)
        let textRect = CGRect(
            x: margin,
            y: margin,
            width: letterBounds.width - margin * 2,
            height: letterBounds.height - margin * 2
        )

        let renderer = UIGraphicsPDFRenderer(bounds: letterBounds)
        return renderer.pdfData { pdfCtx in
            var currentIndex: CFIndex = 0
            let totalLength = fullAttr.length
            var safetyPages = 0

            repeat {
                pdfCtx.beginPage(withBounds: letterBounds, pageInfo: [:])
                let cg = pdfCtx.cgContext
                UIColor.white.setFill()
                cg.fill(letterBounds)

                cg.saveGState()
                cg.textMatrix = .identity
                cg.translateBy(x: 0, y: letterBounds.height)
                cg.scaleBy(x: 1.0, y: -1.0)

                let path = CGPath(rect: textRect, transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: currentIndex, length: 0), path, nil)
                CTFrameDraw(frame, cg)
                cg.restoreGState()

                let visibleRange = CTFrameGetVisibleStringRange(frame)
                let advance = max(1, visibleRange.length)
                currentIndex += advance
                safetyPages += 1
            } while currentIndex < totalLength && safetyPages < 200
        }
    }

    private static func render2DNotebookPagePDF(
        note: QuickNotes.VoiceNote, snapshot: (drawing: PKDrawing, layout: CanvasPageLayout)?
    ) -> Data {
        let drawing = snapshot?.drawing ?? PageStore.load(note.id)
        let layout: CanvasPageLayout
        let text: String
        if let snapshot {
            layout = snapshot.layout
            text = note.typed ?? ""
        } else {
            let migrated = PageStore.loadOrMigrateCanvasLayout(id: note.id, drawing: drawing, fallbackTyped: note.typed ?? "")
            layout = migrated.layout
            text = migrated.cleanedTyped
        }
        let scene = PageTextScene(blocks: layout.blocks(for: text, drawing: drawing),
                                  drawing: drawing, images: layout.images)
        let textBounds = scene.bounds.isNull ? CGRect.zero : scene.bounds
        let canvasBounds = CGRect(
            origin: .zero,
            size: CGSize(
                width: max(PageStore.unitWidth, layout.canvasSize.width, textBounds.maxX),
                height: max(PageStore.unitHeight, layout.canvasSize.height, textBounds.maxY + 20)
            )
        )
        let template = PaperTemplate.resolve(
            note.paperTemplate,
            isLegacySaved: note.paperTemplate == nil
        )
        let hasSummaryCover = !(note.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        guard let pdfData = CFDataCreateMutable(nil, 0),
              let consumer = CGDataConsumer(data: pdfData) else {
            return Data()
        }
        var defaultBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let cg = CGContext(consumer: consumer, mediaBox: &defaultBox, nil) else {
            return Data()
        }

        // Optional Page 1 US Letter AI Summary Cover Sheet when `note.summary != nil`
        if hasSummaryCover {
            var letterBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
            let boxData = Data(bytes: &letterBounds, count: MemoryLayout<CGRect>.size) as CFData
            var coverLines: [String] = []
            if let s = note.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                coverLines.append("OVERVIEW\n\(s)")
            }
            if !note.keyPoints.isEmpty {
                coverLines.append("KEY POINTS\n" + note.keyPoints.map { "• \($0)" }.joined(separator: "\n"))
            }
            if !note.todos.isEmpty {
                coverLines.append("ACTION ITEMS\n" + note.todos.map { "□ \($0)" }.joined(separator: "\n"))
            }
            if let hw = note.handwriting?.trimmingCharacters(in: .whitespacesAndNewlines), !hw.isEmpty {
                coverLines.append("HANDWRITING (OCR)\n\(hw)")
            }

            let attr = NSMutableAttributedString()
            let titlePara = NSMutableParagraphStyle()
            titlePara.paragraphSpacing = 8
            attr.append(NSAttributedString(
                string: (note.title.isEmpty ? "Notebook Page" : note.title) + " — AI Summary\n",
                attributes: [
                    .font: UIFont.systemFont(ofSize: 19, weight: .bold),
                    .foregroundColor: UIColor.black,
                    .paragraphStyle: titlePara,
                ]
            ))
            let bodyPara = NSMutableParagraphStyle()
            bodyPara.lineSpacing = 3
            bodyPara.paragraphSpacing = 10
            attr.append(NSAttributedString(
                string: coverLines.joined(separator: "\n\n"),
                attributes: [
                    .font: UIFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: UIColor(white: 0.14, alpha: 1.0),
                    .paragraphStyle: bodyPara,
                ]
            ))

            let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
            let path = CGPath(rect: letterBounds.insetBy(dx: 48, dy: 48), transform: nil)
            var offset = 0
            while offset < attr.length {
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: offset, length: 0), path, nil)
                let count = CTFrameGetVisibleStringRange(frame).length
                guard count > 0 else { break }
                cg.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                cg.saveGState()
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(letterBounds)
                cg.textMatrix = .identity
                CTFrameDraw(frame, cg)
                cg.restoreGState()
                cg.endPDFPage()
                offset += count
            }
        }

        // Full 2D Freeform Stationery + Floating Images + Typed Text + Ink Sheet
        var sheetBox = canvasBounds
        let sheetBoxData = Data(bytes: &sheetBox, count: MemoryLayout<CGRect>.size) as CFData
        cg.beginPDFPage([kCGPDFContextMediaBox: sheetBoxData] as CFDictionary)
        cg.saveGState()
        cg.translateBy(x: 0, y: canvasBounds.height)
        cg.scaleBy(x: 1.0, y: -1.0)
        UIGraphicsPushContext(cg)

        // 1. Warm `#FAF8F4` stationery background & vector PaperTemplate lines/dots/grid
        PageStore.stationeryColor.setFill()
        cg.fill(canvasBounds)
        drawVectorStationery(in: cg, bounds: canvasBounds, template: template)

        PageStore.drawPhotos(layout, in: cg, clip: canvasBounds)
        scene.draw()

        // 4. Light-trait PKDrawing strokes
        if !drawing.strokes.isEmpty {
            // At most one letter-sized raster per tile, even on a 6 x 20 canvas.
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                for y in stride(from: CGFloat.zero, to: canvasBounds.height, by: PageStore.unitHeight) {
                    for x in stride(from: CGFloat.zero, to: canvasBounds.width, by: PageStore.unitWidth) {
                        let tile = CGRect(x: x, y: y, width: PageStore.unitWidth, height: PageStore.unitHeight)
                            .intersection(canvasBounds)
                        if drawing.bounds.intersects(tile) {
                            autoreleasepool { drawing.image(from: tile, scale: 2).draw(in: tile) }
                        }
                    }
                }
            }
        }

        UIGraphicsPopContext()
        cg.restoreGState()
        cg.endPDFPage()
        cg.closePDF()
        return pdfData as Data
    }

    private static func drawVectorStationery(in cg: CGContext, bounds: CGRect, template: PaperTemplate) {
        let unitW = PageStore.unitWidth
        let unitH = PageStore.unitHeight
        let cols = max(1, Int(round(bounds.width / unitW)))
        let rows = max(1, Int(round(bounds.height / unitH)))

        cg.saveGState()
        switch template {
        case .ruled:
            cg.setStrokeColor(UIColor(red: 0.66, green: 0.73, blue: 0.82, alpha: 0.52).cgColor)
            cg.setLineWidth(0.75)
            for r in 0..<rows {
                let baseY = CGFloat(r) * unitH
                var y: CGFloat = 56
                while y <= unitH - 36 {
                    cg.move(to: CGPoint(x: 0, y: baseY + y))
                    cg.addLine(to: CGPoint(x: bounds.width, y: baseY + y))
                    y += 28
                }
            }
            cg.strokePath()

            cg.setStrokeColor(UIColor(red: 0.84, green: 0.58, blue: 0.58, alpha: 0.38).cgColor)
            cg.setLineWidth(0.85)
            for c in 0..<cols {
                let mx = CGFloat(c) * unitW + 52
                cg.move(to: CGPoint(x: mx, y: 0))
                cg.addLine(to: CGPoint(x: mx, y: bounds.height))
            }
            cg.strokePath()

        case .dotGrid:
            cg.setFillColor(UIColor(red: 0.56, green: 0.61, blue: 0.68, alpha: 0.52).cgColor)
            let step: CGFloat = 24
            for r in 0..<rows {
                let baseY = CGFloat(r) * unitH
                for c in 0..<cols {
                    let baseX = CGFloat(c) * unitW
                    var y: CGFloat = step
                    while y <= unitH - 16 {
                        var x: CGFloat = step
                        while x <= unitW - 16 {
                            cg.fillEllipse(in: CGRect(x: baseX + x - 1, y: baseY + y - 1, width: 2, height: 2))
                            x += step
                        }
                        y += step
                    }
                }
            }

        case .squareGrid:
            cg.setStrokeColor(UIColor(red: 0.68, green: 0.74, blue: 0.80, alpha: 0.42).cgColor)
            cg.setLineWidth(0.6)
            let step: CGFloat = 24
            var x: CGFloat = step
            while x < bounds.width {
                cg.move(to: CGPoint(x: x, y: 0))
                cg.addLine(to: CGPoint(x: x, y: bounds.height))
                x += step
            }
            var y: CGFloat = step
            while y < bounds.height {
                cg.move(to: CGPoint(x: 0, y: y))
                cg.addLine(to: CGPoint(x: bounds.width, y: y))
                y += step
            }
            cg.strokePath()

        case .blank:
            break
        }

        if rows > 1 || cols > 1 {
            cg.setStrokeColor(UIColor(red: 0.60, green: 0.58, blue: 0.54, alpha: 0.45).cgColor)
            cg.setLineWidth(1.0)
            cg.setLineDash(phase: 0, lengths: [6, 4])
            if rows > 1 {
                for r in 1..<rows {
                    let y = CGFloat(r) * unitH
                    cg.move(to: CGPoint(x: 0, y: y))
                    cg.addLine(to: CGPoint(x: bounds.width, y: y))
                }
            }
            if cols > 1 {
                for c in 1..<cols {
                    let x = CGFloat(c) * unitW
                    cg.move(to: CGPoint(x: x, y: 0))
                    cg.addLine(to: CGPoint(x: x, y: bounds.height))
                }
            }
            cg.strokePath()
        }
        cg.restoreGState()
    }
}

// MARK: - Inline Linked WAV Audio Playback Bar (`NoteAudioPlaybackBar`)

@MainActor
final class NoteAudioPlayerModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var errorMessage: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var loadedSourceKey: String?
    private(set) var preparedShareURL: URL?

    func prepareIfNeeded(urls: [URL], title: String, date: Date) {
        let key = urls.map(\.path).joined(separator: "|")
        guard key != loadedSourceKey || player == nil else { return }
        stop()
        player = nil
        duration = 0
        currentTime = 0
        preparedShareURL = nil
        loadedSourceKey = nil
        errorMessage = nil

        guard !urls.isEmpty else { return }
        do {
            let playURL: URL
            if urls.count == 1, let single = urls.first {
                playURL = single
            } else {
                let joined = try NoteExporter.exportConcatenatedWAV(from: urls, title: title, date: date)
                playURL = joined
            }
            let p = try AVAudioPlayer(contentsOf: playURL)
            p.delegate = self
            guard p.prepareToPlay(), p.duration > 0 else { throw NoteExporter.ExportError.noValidAudioSegments }
            player = p
            loadedSourceKey = key
            preparedShareURL = playURL
            duration = max(0, p.duration)
            currentTime = 0
        } catch {
            errorMessage = "Audio unavailable"
        }
    }

    func togglePlayPause(urls: [URL], title: String, date: Date) {
        prepareIfNeeded(urls: urls, title: title, date: date)
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopTimer()
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            player.play()
            isPlaying = true
            startTimer()
        }
    }

    func seek(to seconds: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(0, seconds), max(0, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func stop() {
        stopTimer()
        player?.stop()
        isPlaying = false
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                if !p.isPlaying && self.isPlaying {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.currentTime = 0
            self.stopTimer()
        }
    }
}

struct NoteAudioPlaybackBar: View {
    let urls: [URL]
    let title: String
    let date: Date
    let onShareWAV: () -> Void

    @StateObject private var audio = NoteAudioPlayerModel()
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    audio.togglePlayPause(urls: urls, title: title, date: date)
                } label: {
                    Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(JoatTheme.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(audio.isPlaying ? "Pause recording" : "Play recording")

                VStack(alignment: .leading, spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { isScrubbing ? scrubValue : audio.currentTime },
                            set: { newValue in scrubValue = newValue }
                        ),
                        in: 0...max(audio.duration, 0.1),
                        onEditingChanged: { editing in
                            isScrubbing = editing
                            if !editing {
                                audio.seek(to: scrubValue)
                            }
                        }
                    )
                    .tint(JoatTheme.accent)

                    HStack {
                        Text("\(Self.formatClock(isScrubbing ? scrubValue : audio.currentTime)) / \(Self.formatClock(audio.duration))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if urls.count > 1 {
                            Text("· \(urls.count) segments")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        if let err = audio.errorMessage {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Button(action: onShareWAV) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .padding(8)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share WAV audio")
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            audio.prepareIfNeeded(urls: urls, title: title, date: date)
        }
        .onDisappear {
            audio.stop()
        }
    }

    private static func formatClock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
