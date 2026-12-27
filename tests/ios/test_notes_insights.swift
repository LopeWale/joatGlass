// Unit & UIKit/PencilKit simulator tests for 2D expandable Notes canvas,
// floating CanvasImageItems, unified UndoManager, zero mid-edit token burn,
// NoteClipboard / NoteExporter, and responsive split-layout rules.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_notes_insights.swift

import Foundation

#if !JOAT_COMPILED_WITH_SOURCES
private func resolveSimulatorUDID(env: [String: String]) -> String {
    let listProc = Process()
    listProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    listProc.arguments = ["simctl", "list", "devices", "available", "-j"]
    listProc.environment = env
    let pipe = Pipe()
    listProc.standardOutput = pipe
    try? listProc.run()
    listProc.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] {
        var fallbackIphone: String?
        for (runtime, devices) in devicesByRuntime where runtime.contains("iOS") {
            for dev in devices where (dev["isAvailable"] as? Bool) == true {
                let state = dev["state"] as? String ?? ""
                let name = dev["name"] as? String ?? ""
                let udid = dev["udid"] as? String ?? ""
                if state == "Booted", !udid.isEmpty {
                    return udid
                }
                if fallbackIphone == nil, name.contains("iPhone"), !udid.isEmpty {
                    fallbackIphone = udid
                }
            }
        }
        if let udid = fallbackIphone {
            let boot = Process()
            boot.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            boot.arguments = ["simctl", "boot", udid]
            boot.environment = env
            try? boot.run()
            boot.waitUntilExit()
            return udid
        }
    }
    return "booted"
}

func runEntry() {
    let testFile = URL(fileURLWithPath: #filePath)
    let repoRoot = testFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourcesDir = repoRoot.appendingPathComponent("apps/ios-companion/Sources")

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_test_notes_insights_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var env = ProcessInfo.processInfo.environment
    if env["DEVELOPER_DIR"] == nil {
        let defaultXcode = "/Applications/Xcode.app/Contents/Developer"
        if FileManager.default.fileExists(atPath: defaultXcode) {
            env["DEVELOPER_DIR"] = defaultXcode
        }
    }

    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: sourcesDir,
        includingPropertiesForKeys: nil
    ) else {
        fputs("Failed to list Sources directory at \(sourcesDir.path)\n", stderr)
        exit(1)
    }

    var swiftInputs: [String] = []
    for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where url.pathExtension == "swift" {
        if url.lastPathComponent == "JOATBrainApp.swift" {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
                fputs("Failed to read JOATBrainApp.swift\n", stderr)
                exit(1)
            }
            let stripped = raw.replacingOccurrences(of: "\n@main\n", with: "\n// @main\n")
            let staged = tempDir.appendingPathComponent("JOATBrainApp_NoMain.swift")
            try? stripped.write(to: staged, atomically: true, encoding: .utf8)
            swiftInputs.append(staged.path)
        } else {
            swiftInputs.append(url.path)
        }
    }

    let mainSwift = tempDir.appendingPathComponent("main.swift")
    let appBundle = tempDir.appendingPathComponent("NotesInsightsRunner.app", isDirectory: true)
    try? FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
    let infoPlist = appBundle.appendingPathComponent("Info.plist")
    let plistXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleIdentifier</key>
        <string>com.joat.test.notes-insights</string>
        <key>CFBundleName</key>
        <string>notes_insights_runner</string>
        <key>CFBundleExecutable</key>
        <string>notes_insights_runner</string>
        <key>CFBundleVersion</key>
        <string>1</string>
    </dict>
    </plist>
    """
    try? plistXML.write(to: infoPlist, atomically: true, encoding: .utf8)
    let outBinary = appBundle.appendingPathComponent("notes_insights_runner")
    do {
        try FileManager.default.copyItem(at: testFile, to: mainSwift)
    } catch {
        fputs("Failed to stage main.swift: \(error)\n", stderr)
        exit(1)
    }

    let compile = Process()
    compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compile.arguments = [
        "--sdk", "iphonesimulator",
        "swiftc",
        "-target", "arm64-apple-ios26.0-simulator",
        "-swift-version", "5",
        "-suppress-warnings",
        "-DDEBUG",
        "-DJOAT_COMPILED_WITH_SOURCES",
        "-Xlinker", "-sectcreate",
        "-Xlinker", "__TEXT",
        "-Xlinker", "__info_plist",
        "-Xlinker", infoPlist.path,
    ] + swiftInputs + [mainSwift.path, "-o", outBinary.path]
    compile.environment = env
    do {
        try compile.run()
        compile.waitUntilExit()
    } catch {
        fputs("Failed to launch swiftc: \(error)\n", stderr)
        exit(1)
    }
    if compile.terminationStatus != 0 {
        exit(compile.terminationStatus)
    }

    let simUDID = resolveSimulatorUDID(env: env)
    let runProc = Process()
    runProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    runProc.arguments = ["simctl", "spawn", simUDID, outBinary.path]
    runProc.environment = env
    do {
        try runProc.run()
        runProc.waitUntilExit()
        exit(runProc.terminationStatus)
    } catch {
        fputs("Failed to spawn simulator test runner: \(error)\n", stderr)
        exit(1)
    }
}

runEntry()
#else
import UIKit
import SwiftUI
import PencilKit
import CoreGraphics

private var passed = 0
private func expect(_ c: @autoclosure () -> Bool, _ m: String, line: UInt = #line) {
    if !c() { fputs("FAIL [line \(line)]: \(m)\n", stderr); exit(1) }
    passed += 1
}
private func expectEqual<T: Equatable>(_ a: T, _ e: T, _ m: String, line: UInt = #line) {
    if a != e { fputs("FAIL [line \(line)]: \(m)\n  actual:   \(a)\n  expected: \(e)\n", stderr); exit(1) }
    passed += 1
}
private func near(_ a: Double, _ b: Double, tol: Double = 0.01) -> Bool { abs(a - b) < tol }

private final class DummyPluginLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ message: [String: Any]) { sent.append(message) }
}

private final class CountingURLProtocol: URLProtocol {
    static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestCount += 1
        let replyText = "TITLE: 2D Canvas Summary\nSUMMARY: Composite diagram and ink notes.\nKEY POINTS:\n- Diagram reviewed\nNEXT STEPS:\n- none"
        let body: [String: Any] = [
            "reply": replyText,
            "choices": [
                ["message": ["role": "assistant", "content": replyText]]
            ],
            "conversationId": "conv-test"
        ]
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let resp = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeSolidImage(size: CGSize, color: UIColor) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
        color.setFill()
        ctx.fill(CGRect(origin: .zero, size: size))
    }
}

private func makeSampleStroke(from start: CGPoint, to end: CGPoint, color: UIColor = .black) -> PKStroke {
    let ink = PKInk(.pen, color: color)
    let pts = [start, CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5), end].enumerated().map { idx, p in
        PKStrokePoint(
            location: p,
            timeOffset: TimeInterval(idx) * 0.02,
            size: CGSize(width: 6, height: 6),
            opacity: 1,
            force: 1,
            azimuth: 0,
            altitude: .pi / 2
        )
    }
    return PKStroke(ink: ink, path: PKStrokePath(controlPoints: pts, creationDate: Date()))
}

// MARK: - 1. Pure NotesInsights Math & Zoom / Non-Negative Centering Rules

private func testPureNotesInsightsRules() {
    expectEqual(
        NotesInsights.shouldShowInlineEditorCard(hasSummary: false, hasKeyPoints: false, hasTodos: false, reading: false, summarizing: false),
        false,
        "unsummarized page shows no shifting AI banner above the canvas while editing"
    )
    expectEqual(
        NotesInsights.shouldShowInlineEditorCard(hasSummary: true, hasKeyPoints: false, hasTodos: false, reading: false, summarizing: false),
        true,
        "previously summarized page keeps its summary card visible"
    )
    expectEqual(
        NotesInsights.shouldShowInlineEditorCard(hasSummary: false, hasKeyPoints: false, hasTodos: false, reading: true, summarizing: false),
        true,
        "manual inspector OCR shows progress"
    )

    let phoneFit = 390.0 / 612.0
    let z = NotesInsights.zoomLimits(fit: phoneFit)
    expect(near(z.min, 0.25, tol: 0.0001), "zoomLimits min allows multi-sheet birds-eye zoom-out (0.25)")
    expect(z.min < phoneFit, "minimum is below width-fit")
    expect(z.max >= 4.0, "zoom IN to at least 4×")

    let narrowFit = 0.5
    let zNarrow = NotesInsights.zoomLimits(fit: narrowFit)
    expect(near(zNarrow.min, 0.20, tol: 0.0001), "zoomLimits min scales down when fit * 0.4 < 0.25")

    let duo = NotesInsights.zoomLimits(fit: 1100.0 / 612.0)
    expect(duo.min <= 0.25 && duo.max >= 4.0 && duo.max > duo.min, "unfolded Duo: out and in")
    expect(near(NotesInsights.clampZoom(0.01, fit: phoneFit), 0.25, tol: 0.0001), "clamps to 0.25 minimum")
    expect(near(NotesInsights.clampZoom(100, fit: phoneFit), z.max, tol: 0.0001), "clamps to maximum")
    expect(near(NotesInsights.clampZoom(phoneFit * 0.7, fit: phoneFit), phoneFit * 0.7, tol: 0.0001), "keeps a zoomed-out scale")

    // Centering inset strictly >= 16 pt even when scaled content is wider/taller than scroll bounds!
    let centeredSmall = NotesInsights.canvasCenteringInset(
        scaledContent: (width: 200, height: 300),
        scrollBounds: (width: 400, height: 800)
    )
    expect(near(centeredSmall.left, 100) && near(centeredSmall.top, 250), "smaller canvas sits centered")

    let zoomedOverflow = NotesInsights.canvasCenteringInset(
        scaledContent: (width: 1400, height: 2400),
        scrollBounds: (width: 390, height: 844)
    )
    expectEqual(zoomedOverflow.left, 16.0, "left centering inset never drops below 16 pt (zero left-edge clipping)")
    expectEqual(zoomedOverflow.top, 16.0, "top centering inset never drops below 16 pt")

    expectEqual(NotesInsights.ocrOrder(hasClaude: true, hasGemini: true), [.claude, .gemini], "Claude first, Gemini fallback")
    expectEqual(NotesInsights.ocrOrder(hasClaude: true, hasGemini: false), [.claude], "Claude only")
    expectEqual(NotesInsights.ocrOrder(hasClaude: false, hasGemini: true), [.gemini], "Gemini-only still works")
    expectEqual(NotesInsights.ocrOrder(hasClaude: false, hasGemini: false), [], "nothing configured")

    expectEqual(NotesInsights.status(reading: true, summarizing: false, configured: true, hasSummary: false, stale: false, hasContent: true),
                .readingHandwriting, "reading wins")
    expectEqual(NotesInsights.status(reading: false, summarizing: true, configured: true, hasSummary: true, stale: true, hasContent: true),
                .summarizing, "summarizing")
    expectEqual(NotesInsights.status(reading: false, summarizing: false, configured: false, hasSummary: false, stale: false, hasContent: true),
                .noKey, "clear message without an AI key")
    expectEqual(NotesInsights.status(reading: false, summarizing: false, configured: true, hasSummary: true, stale: false, hasContent: true),
                .ready, "ready")
    expectEqual(NotesInsights.status(reading: false, summarizing: false, configured: true, hasSummary: true, stale: true, hasContent: true),
                .stale, "edited since the summary")
    expectEqual(NotesInsights.status(reading: false, summarizing: false, configured: true, hasSummary: false, stale: false, hasContent: false),
                .empty, "blank page")
    expectEqual(NotesInsights.status(reading: false, summarizing: false, configured: true, hasSummary: false, stale: false, hasContent: true),
                .pending, "content waiting for page close")

    expectEqual(NotesInsights.rowLine(summary: "  Send Liam slides Friday.  ", keyPoints: ["x"], paragraphs: ["raw"]), "Send Liam slides Friday.", "summary first")
    expectEqual(NotesInsights.rowLine(summary: nil, keyPoints: ["Book review room"], paragraphs: ["raw"]), "Book review room", "then key point")
    expectEqual(NotesInsights.rowLine(summary: "", keyPoints: [], paragraphs: ["", "first words"]), "first words", "then text")
    expectEqual(NotesInsights.rowLine(summary: nil, keyPoints: [], paragraphs: []), nil, "nothing")

    var q = NotesInsights.RunQueue()
    expect(q.begin("a"), "first run starts")
    expect(!q.begin("a"), "second concurrent run does not start")
    expect(q.isRunning("a"), "running")
    expect(q.begin("b"), "other notes are independent")
    expect(q.finish("a"), "a request while running asks for one rerun")
    expect(!q.isRunning("a"), "finished")
    expect(q.begin("a"), "rerun starts")
    expect(!q.finish("a"), "no further rerun")
    expect(!q.finish("b"), "b had no queued request")
}

// MARK: - 2. Non-Destructive `<id>.page.json` & `draft.json` -> `<id>.canvas.json` Migration

@MainActor
private func testLegacyPageAndDraftMigration() {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_canvas_mig_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    try? fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    let previousOverride = PageStore.directoryOverride
    PageStore.directoryOverride = pagesDir
    defer {
        PageStore.directoryOverride = previousOverride
        try? fm.removeItem(at: rootDir)
    }

    // 2a. Legacy <id>.page.json + <id>-abc123.jpg -> <id>.canvas.json
    let id = "legacy-page-01"
    let jpgName = "\(id)-abc123.jpg"
    let jpgURL = pagesDir.appendingPathComponent(jpgName)
    let legacyImg = makeSolidImage(size: CGSize(width: 400, height: 200), color: .systemBlue)
    try! legacyImg.jpegData(compressionQuality: 0.85)!.write(to: jpgURL)

    let legacyRich = PageStore.RichPage(segments: [
        .init(image: jpgName),
        .init(text: "\u{FFFC}Hello 2D world")
    ])
    try! JSONEncoder().encode(legacyRich).write(to: PageStore.richURL(id))

    let migrated = PageStore.loadOrMigrateCanvasLayout(
        id: id,
        drawing: PKDrawing(),
        fallbackTyped: "\u{FFFC}Fallback"
    )
    expectEqual(migrated.migratedLegacyRich, true, "Flags migration from legacy .page.json")
    expect(fm.fileExists(atPath: PageStore.canvasURL(id).path), "<id>.canvas.json written to disk")
    expect(!fm.fileExists(atPath: PageStore.richURL(id).path), "<id>.page.json removed after .canvas.json write")
    expect(fm.fileExists(atPath: jpgURL.path), "<id>-abc123.jpg preserved untouched on disk")
    expectEqual(migrated.cleanedTyped, "Hello 2D world", "U+FFFC stripped cleanly during migration")
    expectEqual(migrated.layout.images.count, 1, "Migrated 1 CanvasImageItem")
    expectEqual(migrated.layout.images[0].filename, jpgName, "Preserves JPEG filename")
    expect(near(Double(migrated.layout.images[0].frame.origin.x), 24.0), "Migrated image stacked at x == 24")
    expect(near(Double(migrated.layout.images[0].frame.origin.y), 24.0), "Migrated image stacked at y == 24")
    expect(near(Double(migrated.layout.images[0].frame.width), 400.0), "Migrated 400px image keeps natural width <= 564")
    expect(near(Double(migrated.layout.images[0].frame.height), 200.0), "Migrated image keeps proportional height")
    expectEqual(PageStore.imageNames(id), [jpgName], "PageStore.imageNames reads <id>.canvas.json")

    // 2b. Legacy draft.json + draft-def456.jpg -> <resolvedId>.canvas.json + <resolvedId>-def456.jpg
    let link = DummyPluginLink()
    let hud = Hud(link: link)
    let qn = QuickNotes(link: link, hud: hud, directory: rootDir)

    let draftJpgURL = pagesDir.appendingPathComponent("draft-def456.jpg")
    try! makeSolidImage(size: CGSize(width: 300, height: 150), color: .systemTeal)
        .jpegData(compressionQuality: 0.85)!
        .write(to: draftJpgURL)
    let legacyDraft = PageStore.Draft(
        noteId: nil,
        typed: "\u{FFFC}Recovered draft line",
        inkChanged: true,
        updated: Date()
    )
    try! JSONEncoder().encode(legacyDraft).write(to: pagesDir.appendingPathComponent("draft.json"))

    Notebook.recoverDraft(quickNotes: qn)

    expect(!fm.fileExists(atPath: pagesDir.appendingPathComponent("draft.json").path), "draft.json cleared after recovery")
    expect(!fm.fileExists(atPath: draftJpgURL.path), "draft-def456.jpg renamed out of draft prefix")
    guard let recoveredNote = qn.savedNotes.first else {
        expect(false, "Expected recovered draft page in QuickNotes.savedNotes")
        return
    }
    let resolvedId = recoveredNote.id
    let renamedJpg = pagesDir.appendingPathComponent("\(resolvedId)-def456.jpg")
    expect(fm.fileExists(atPath: renamedJpg.path), "draft-def456.jpg renamed to <resolvedId>-def456.jpg")
    expect(fm.fileExists(atPath: PageStore.canvasURL(resolvedId).path), "<resolvedId>.canvas.json written during draft recovery")
    expectEqual(recoveredNote.typed, "Recovered draft line", "Recovered draft strips U+FFFC from typed text")
    expectEqual(PageStore.imageNames(resolvedId), ["\(resolvedId)-def456.jpg"], "Recovered canvas layout references renamed JPEG")
}

// MARK: - 3. Viewport-Centered Insertion, 2D Auto-Expansion, Handles/Pencil Pass-Through, & Unified UndoManager

@MainActor
private func test2DCanvasFloatingImagesAndUnifiedUndo() {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_canvas_2d_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    try? fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    let previousOverride = PageStore.directoryOverride
    PageStore.directoryOverride = pagesDir
    defer {
        PageStore.directoryOverride = previousOverride
        try? fm.removeItem(at: rootDir)
    }

    let noteId = "canvas-2d-undo-01"
    let controller = PageEditorController(
        noteId: noteId,
        typedText: "",
        drawing: PKDrawing(),
        template: .dotGrid
    )
    expectEqual(controller.canvasSize, CGSize(width: 612, height: 792), "Starts at 1x1 US Letter sheet (612x792)")

    // Pan viewport to (500, 700, 390, 600) -> center is (695, 1000)
    let pannedViewport = CGRect(x: 500, y: 700, width: 390, height: 600)
    let diagram = makeSolidImage(size: CGSize(width: 400, height: 200), color: .systemRed)
    controller.insertImages([diagram], visibleCanvasRect: pannedViewport)

    expectEqual(controller.images.count, 1, "Inserted 1 floating CanvasImageItem")
    let inserted = controller.images[0]
    expect(near(Double(inserted.frame.midX), 695.0, tol: 0.5), "Inserted image centered horizontally at viewport midX (695)")
    expect(near(Double(inserted.frame.midY), 1000.0, tol: 0.5), "Inserted image centered vertically at viewport midY (1000)")
    expectEqual(controller.canvasSize, CGSize(width: 1224, height: 1584), "Canvas auto-expands in 2D to 1224x1584 (2x2 sheets)")

    // Verify FloatingImageOverlayView >= 44x44 pt corner handles & Apple Pencil pass-through in .write mode
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let page = PageView(controller: controller)
    page.frame = window.bounds
    window.addSubview(page)
    page.layoutIfNeeded()

    expectEqual(page.floatingImageViews.count, 1, "PageView mounts FloatingImageOverlayView for CanvasImageItem")
    let overlay = page.floatingImageViews[0]
    for corner in FloatingImageOverlayView.Corner.allCases {
        let hitRect = overlay.cornerHandleHitRect(for: corner)
        expect(hitRect.width >= 44.0 && hitRect.height >= 44.0, "Corner \(corner) handle hit target is >= 44x44 pt (got \(hitRect.size))")
    }
    expectEqual(
        overlay.shouldPassThroughTouch(touchType: .pencil, mode: .write),
        true,
        "Apple Pencil strokes in .write mode pass straight through FloatingImageOverlayView to PKCanvasView"
    )
    expectEqual(
        overlay.shouldPassThroughTouch(touchType: .direct, mode: .write),
        false,
        "Finger touches can select/manipulate FloatingImageOverlayView"
    )

    // Unified chronological UndoManager:
    // (Already performed #1: insertImages)
    // #2: Add a PKStroke
    let stroke = makeSampleStroke(from: CGPoint(x: 120, y: 160), to: CGPoint(x: 280, y: 220))
    let drawingWithStroke = PKDrawing(strokes: [stroke])
    controller.applyDrawing(drawingWithStroke)
    expectEqual(controller.drawing.strokes.count, 1, "1 PKStroke recorded on controller")

    // #3: Move the image to (900, 1100)
    let originalFrame = inserted.frame
    let movedFrame = CGRect(origin: CGPoint(x: 900, y: 1100), size: originalFrame.size)
    controller.moveImage(id: inserted.id, from: originalFrame, to: movedFrame)
    expectEqual(controller.images.first?.frame, movedFrame, "Image moved to (900, 1100)")
    expect(controller.canvasSize.width >= 1224 && controller.canvasSize.height >= 1584, "Canvas encloses moved image in 2D")

    // #4: Delete the image
    controller.deleteImage(id: inserted.id)
    expectEqual(controller.images.count, 0, "Image deleted")

    // Undo 3 times in exact reverse chronological order!
    expect(controller.canUndo, "Controller has undo actions")
    controller.undo()
    expectEqual(controller.images.count, 1, "Undo #1 restores deleted image")
    expectEqual(controller.images.first?.frame, movedFrame, "Restored image is at moved frame before undoing drag")
    expectEqual(controller.drawing.strokes.count, 1, "PKStroke still present after Undo #1")

    controller.undo()
    expectEqual(controller.images.first?.frame, originalFrame, "Undo #2 restores pre-drag image frame")
    expectEqual(controller.drawing.strokes.count, 1, "PKStroke still present after Undo #2")

    controller.undo()
    expectEqual(controller.drawing.strokes.count, 0, "Undo #3 removes PKStroke in reverse chronological order")
    expectEqual(controller.images.count, 1, "Inserted image remains after undoing later PKStroke")

    // Redo restores the PKStroke
    expect(controller.canRedo, "Controller supports redo after undo")
    controller.redo()
    expectEqual(controller.drawing.strokes.count, 1, "Redo re-applies PKStroke")

    page.discardDraft()
    page.removeFromSuperview()
}

// MARK: - 4. Review Focus #3: Empty-Drawing Preservation, Undo Across Rotation, & Zoom-Out .pencilOnly Guard

@MainActor
private func testEmptyDrawingPreservationRotationUndoAndZoomOutGuard() {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_canvas_rf3_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    try? fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    let previousOverride = PageStore.directoryOverride
    PageStore.directoryOverride = pagesDir
    defer {
        PageStore.directoryOverride = previousOverride
        try? fm.removeItem(at: rootDir)
    }

    let link = DummyPluginLink()
    let hud = Hud(link: link)
    let qn = QuickNotes(link: link, hud: hud, directory: rootDir)

    let noteId = "rf3-page-01"
    let controller = PageEditorController(
        noteId: noteId,
        typedText: "",
        drawing: PKDrawing(),
        template: .ruled
    )
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let page = PageView(controller: controller, quickNotes: qn)
    page.frame = window.bounds
    window.addSubview(page)
    page.layoutIfNeeded()

    // Draw 1 stroke and save -> <id>.drawing exists on disk
    let stroke = makeSampleStroke(from: CGPoint(x: 40, y: 80), to: CGPoint(x: 220, y: 110))
    controller.applyDrawing(PKDrawing(strokes: [stroke]))
    controller.saveLocalToDisk(quickNotes: qn)
    expect(fm.fileExists(atPath: PageStore.url(noteId).path), "<id>.drawing written when page has 1 stroke")

    // Erase all strokes and save -> <id>.drawing MUST still exist on disk!
    controller.applyDrawing(PKDrawing())
    expectEqual(controller.drawing.strokes.isEmpty, true, "All strokes erased in memory")
    controller.saveLocalToDisk(quickNotes: qn)
    expect(
        fm.fileExists(atPath: PageStore.url(noteId).path),
        "Erasing all strokes and saving MUST NOT delete <id>.drawing mid-session"
    )

    // Simulate portrait -> landscape rotation (390x844 -> 844x390), then undo!
    window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
    page.frame = window.bounds
    page.layoutIfNeeded()
    expect(page.scrollView.contentInset.left >= 16.0, "Landscape centering inset >= 16 pt")

    controller.undo()
    expectEqual(controller.drawing.strokes.count, 1, "Undo after portrait -> landscape rotation restores erased PKStroke")
    expectEqual(page.canvas.drawing.strokes.count, 1, "PKCanvasView reflects restored stroke after rotation undo")

    // Zoom-out finger-erase guard: < 0.75 * fitWidthScale -> .pencilOnly; >= fitWidthScale -> .default
    // (NOT .anyInput, which ignores PencilKit's "Draw with Finger" toggle / prefersPencilOnlyDrawing!)
    let fit = page.fitWidthScale
    expect(fit > 0, "fitWidthScale computed > 0")
    page.setZoomScale(fit * 0.5)
    expectEqual(
        page.canvas.drawingPolicy,
        .pencilOnly,
        "Zooming out to 0.5x fitWidthScale switches PKCanvasView to .pencilOnly to prevent accidental finger erase"
    )
    expect(page.scrollView.contentInset.left >= 16.0, "Zoomed-out centering inset stays >= 16 pt")

    page.setZoomScale(fit * 1.5)
    expectEqual(
        page.canvas.drawingPolicy,
        .default,
        "Zooming back in >= 0.75x fitWidthScale restores .default drawingPolicy (honoring PKToolPicker Draw with Finger toggle)"
    )
    expect(
        page.canvas.drawingPolicy != .anyInput,
        "NEGATIVE: Notebook canvas must never force .anyInput (which bypasses Draw with Finger OFF)"
    )
    expect(page.scrollView.contentInset.left >= 16.0, "Zoomed-in centering inset never goes negative (>= 16 pt)")

    page.discardDraft()
    page.removeFromSuperview()
}

// MARK: - 5. Zero Mid-Edit Token Burn, `[Write | Type] | AI Summary | Save`, & 2D Composite OCR Tiles

@MainActor
private func testZeroMidEditTokenBurnAndCompositeOCRTiles() async {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_canvas_ai_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    try? fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    let previousOverride = PageStore.directoryOverride
    PageStore.directoryOverride = pagesDir
    let prevAutoSum = JOATSettings.shared.notes.autoSummarizeOnSave
    let prevEngine = JOATSettings.shared.ai.engineChoice
    JOATSettings.shared.ai.engineChoice = .mac
    defer {
        JOATSettings.shared.ai.engineChoice = prevEngine
        JOATSettings.shared.notes.autoSummarizeOnSave = prevAutoSum
        PageStore.directoryOverride = previousOverride
        try? fm.removeItem(at: rootDir)
    }

    let urlConfig = URLSessionConfiguration.ephemeral
    urlConfig.protocolClasses = [CountingURLProtocol.self]
    let mockSession = URLSession(configuration: urlConfig)
    CountingURLProtocol.requestCount = 0

    let link = DummyPluginLink()
    let hud = Hud(link: link)
    let qn = QuickNotes(link: link, hud: hud, directory: rootDir)
    qn.macLink = MacLink(
        config: MacLink.Config(url: "https://mac-mini.example.ts.net/agent", token: "tok"),
        session: mockSession
    )

    let noteId = "zero-burn-page-01"
    JOATSettings.shared.notes.autoSummarizeOnSave = true
    let controller = PageEditorController(
        noteId: noteId,
        typedText: "Initial architecture notes",
        drawing: PKDrawing(),
        template: .ruled
    )
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let page = PageView(controller: controller, quickNotes: qn)
    page.frame = window.bounds
    window.addSubview(page)
    page.layoutIfNeeded()

    // Insert a red diagram + overlapping black ink stroke
    let redDiagram = makeSolidImage(size: CGSize(width: 300, height: 200), color: .red)
    controller.insertImages([redDiagram], visibleCanvasRect: CGRect(x: 0, y: 0, width: 390, height: 600))
    let imgFrame = controller.images[0].frame
    let overlappingStroke = makeSampleStroke(
        from: CGPoint(x: imgFrame.minX + 10, y: imgFrame.midY),
        to: CGPoint(x: imgFrame.maxX + 80, y: imgFrame.midY),
        color: .black
    )
    controller.applyDrawing(PKDrawing(strokes: [overlappingStroke]))

    // Post willResignActiveNotification & call PageCanvas.dismantleUIView -> MUST make 0 network calls!
    NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
    PageCanvas.dismantleUIView(page, coordinator: ())
    try? await Task.sleep(nanoseconds: 100_000_000)
    expectEqual(CountingURLProtocol.requestCount, 0, "willResignActive and dismantleUIView make 0 OCR/summary network calls")

    // Turn AI Summary OFF and tap Save -> 0 network calls, needsOCR persisted true!
    JOATSettings.shared.notes.autoSummarizeOnSave = false
    controller.saveAndSummarizeIfEnabled(quickNotes: qn)
    try? await Task.sleep(nanoseconds: 100_000_000)
    expectEqual(CountingURLProtocol.requestCount, 0, "Save with AI Summary OFF makes 0 network calls")
    let savedOff = qn.savedNotes.first(where: { $0.id == noteId })
    expectEqual(savedOff?.needsOCR, true, "Save with AI Summary OFF persists needsOCR == true for future save")

    // Verify 2D compositeOCRTiles renders <= 1568px JPEG integrating both CanvasImageItem and overlapping ink stroke
    let layout = CanvasPageLayout(version: 1, canvasSize: controller.canvasSize, images: controller.images)
    let tiles = PageStore.compositeOCRTiles(
        drawing: controller.drawing,
        layout: layout,
        pagesDirectory: pagesDir
    )
    expect(!tiles.isEmpty, "compositeOCRTiles renders non-empty JPEG tile for occupied region")
    if let firstTileData = tiles.first, let tileImage = UIImage(data: firstTileData), let cg = tileImage.cgImage {
        let longEdgePx = max(cg.width, cg.height)
        expect(longEdgePx > 0 && longEdgePx <= 1568, "Composite OCR tile long edge capped at <= 1568 px (got \(longEdgePx))")
    } else {
        expect(false, "Composite OCR tile must decode as valid JPEG UIImage")
    }

    // Turn AI Summary ON and tap Save -> triggers post-save summary!
    JOATSettings.shared.notes.autoSummarizeOnSave = true
    controller.saveAndSummarizeIfEnabled(quickNotes: qn)
    for _ in 0..<40 where (qn.savedNotes.first(where: { $0.id == noteId })?.summary) == nil {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expect(CountingURLProtocol.requestCount >= 1, "Save with AI Summary ON triggers summary when dirty/needsOCR")
    expectEqual(
        qn.savedNotes.first(where: { $0.id == noteId })?.summary,
        "Composite diagram and ink notes.",
        "Post-save AI summary lands on VoiceNote"
    )

    page.discardDraft()
    page.removeFromSuperview()
}

// MARK: - 6. Task 8: `NoteClipboard`, `.md`/`.txt`/`.pdf`/`.wav` `NoteExporter`, & Truncated WAV Resilience

@MainActor
private func testNoteClipboardAndMultiFormatExporter() throws {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_exporter_test_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    let audioDir = rootDir.appendingPathComponent("audio", isDirectory: true)
    try fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
    let previousOverride = PageStore.directoryOverride
    PageStore.directoryOverride = pagesDir
    defer {
        PageStore.directoryOverride = previousOverride
        try? fm.removeItem(at: rootDir)
    }

    // 6a. NoteClipboard one-tap copy + receipt string
    // (`simctl spawn` CLI binaries have no foreground scene for pboardd XPC, so verify both
    // the default UIPasteboard.general entry point and pasteboard string mutation.)
    final class TestPasteboard: NotePasteboardWriting {
        var string: String?
    }
    let defaultReceipt = NoteClipboard.copy("Action item: ship G2 build", label: "Overview")
    expectEqual(defaultReceipt, "Copied Overview", "NoteClipboard default UIPasteboard.general call returns confirmation label")
    let testBoard = TestPasteboard()
    let receipt = NoteClipboard.copy("Action item: ship G2 build", label: "Overview", pasteboard: testBoard)
    expectEqual(receipt, "Copied Overview", "NoteClipboard returns human-readable confirmation label")
    expectEqual(testBoard.string, "Action item: ship G2 build", "NoteClipboard writes exact text to pasteboard.string")

    // 6b. Markdown vs Plain Text export formatting
    let fixedDate = Date(timeIntervalSince1970: 1_765_300_000)
    let sampleVoiceNote = QuickNotes.VoiceNote(
        id: "vn-export-01",
        title: "Quarterly Review",
        state: "saved",
        created: fixedDate,
        updated: fixedDate,
        paragraphs: ["First paragraph from room speaker.", "Second paragraph with Q1 metrics."],
        summary: "Reviewed Q4 goals and finalized Q1 hardware schedule.",
        keyPoints: ["Hardware uplink loss is 0.00%", "SpeechTranscriber captures 1.95x words"],
        todos: ["Send slides by Friday", "Tag release candidate"],
        cues: ["Concept: SpeechTranscriber — Conversational progressive preset"]
    )

    let md = NoteExporter.markdown(for: sampleVoiceNote, includeCues: true)
    expect(md.contains("# Quarterly Review"), "Markdown includes H1 title")
    expect(md.contains("## Overview"), "Markdown includes ## Overview section")
    expect(md.contains("## Key Points"), "Markdown includes ## Key Points section")
    expect(md.contains("## Action Items"), "Markdown includes ## Action Items section")
    expect(md.contains("## AI Cues"), "Markdown includes ## AI Cues section")
    expect(md.contains("## Transcript"), "Markdown includes ## Transcript section")

    let txt = NoteExporter.plainText(for: sampleVoiceNote, includeCues: true)
    expect(!txt.contains("## "), "Plain text contains zero '## ' Markdown prefixes")
    expect(txt.contains("Quarterly Review") && txt.contains("First paragraph from room speaker."), "Plain text preserves content")

    let mdURL = try NoteExporter.exportVoiceNote(sampleVoiceNote, format: .markdown, includeCues: true)
    expect(mdURL.path.contains("/JOATExports/"), "Exports written under temporaryDirectory/JOATExports/")
    expectEqual(mdURL.pathExtension, "md", "Markdown export uses .md extension")

    let txtURL = try NoteExporter.exportVoiceNote(sampleVoiceNote, format: .plainText, includeCues: false)
    expectEqual(txtURL.pathExtension, "txt", "Plain text export uses .txt extension")

    // 6c. 2D Freeform Notebook Page PDF (1224x1584 canvasSize + cover/summary page) & US Letter Text/Prep PDFs
    let pageId = "page-2d-pdf-01"
    let imgFile = PageStore.storeImage(makeSolidImage(size: CGSize(width: 320, height: 180), color: .systemGreen), for: pageId)!
    let pageLayout = CanvasPageLayout(
        version: 1,
        canvasSize: CGSize(width: 1224, height: 1584),
        images: [CanvasImageItem(filename: imgFile, frame: CGRect(x: 640, y: 820, width: 280, height: 160), zIndex: 0)]
    )
    PageStore.saveCanvasLayout(pageLayout, pageId)
    let stroke = makeSampleStroke(from: CGPoint(x: 80, y: 120), to: CGPoint(x: 700, y: 900))
    PageStore.save(PKDrawing(strokes: [stroke]), pageId)

    let sample2DPageNote = QuickNotes.VoiceNote(
        id: pageId,
        title: "2D Architecture Board",
        state: "saved",
        created: fixedDate,
        updated: fixedDate,
        paragraphs: ["System diagram notes"],
        summary: "2D multi-sheet architecture overview.",
        keyPoints: ["2x2 sheet layout"],
        todos: ["Share PDF"],
        page: true,
        typed: "System diagram notes",
        handwriting: "Arrow to G2 HUD",
        paperTemplate: PaperTemplate.dotGrid.rawValue
    )

    let pagePDFURL = try NoteExporter.exportVoiceNote(sample2DPageNote, format: .pdf)
    let pagePDFData = try Data(contentsOf: pagePDFURL)
    expect(pagePDFData.starts(with: Data("%PDF-".utf8)), "Notebook page PDF begins with %PDF- header")
    if let pdfDoc = CGPDFDocument(pagePDFURL as CFURL) {
        expectEqual(pdfDoc.numberOfPages, 2, "Summarized 2D page PDF includes AI summary cover sheet + 2D canvas sheet")
        if let coverPage = pdfDoc.page(at: 1), let canvasPage = pdfDoc.page(at: 2) {
            let coverBox = coverPage.getBoxRect(.mediaBox)
            let canvasBox = canvasPage.getBoxRect(.mediaBox)
            expect(near(Double(coverBox.width), 612.0) && near(Double(coverBox.height), 792.0), "Cover page is US Letter (612x792)")
            expect(near(Double(canvasBox.width), 1224.0) && near(Double(canvasBox.height), 1584.0), "Canvas PDF page matches 2D canvasSize (1224x1584)")
        } else {
            expect(false, "Expected 2 readable CGPDFPages")
        }
    } else {
        expect(false, "CGPDFDocument failed to open exported 2D page PDF")
    }

    let sampleTextNote = QuickNotes.TextNote(
        id: "tn-pdf-01",
        text: "Quick text note for US Letter PDF export verification.",
        created: fixedDate,
        updated: fixedDate,
        deleted: false,
        summary: "Short text note summary."
    )
    let textPDFURL = try NoteExporter.exportTextNote(sampleTextNote, format: .pdf)
    if let textDoc = CGPDFDocument(textPDFURL as CFURL), let p1 = textDoc.page(at: 1) {
        let box = p1.getBoxRect(.mediaBox)
        expect(near(Double(box.width), 612.0) && near(Double(box.height), 792.0), "TextNote PDF uses US Letter (612x792)")
    } else {
        expect(false, "Expected valid US Letter PDF for TextNote")
    }

    let samplePrepNote = Prep.Note(
        id: "prep-pdf-01",
        title: "Board Prep",
        named: true,
        items: [Prep.Item(id: "i1", title: "Deck", source: "PDF · deck.pdf", text: "Slide 1 metrics", added: fixedDate)],
        points: ["Highlight 1.95x STT gain"],
        added: fixedDate,
        updated: fixedDate
    )
    let prepPDFURL = try NoteExporter.exportPrepNote(samplePrepNote, format: .pdf)
    if let prepDoc = CGPDFDocument(prepPDFURL as CFURL), let p1 = prepDoc.page(at: 1) {
        let box = p1.getBoxRect(.mediaBox)
        expect(near(Double(box.width), 612.0) && near(Double(box.height), 792.0), "Prep.Note PDF uses US Letter (612x792)")
    } else {
        expect(false, "Expected valid US Letter PDF for Prep.Note")
    }

    // 6d. Review Focus #4 — Multi-segment .wav concatenation skipping missing & <44-byte truncated files
    let seg1 = audioDir.appendingPathComponent("seg1.wav")
    let missing = audioDir.appendingPathComponent("missing.wav")
    let truncated = audioDir.appendingPathComponent("truncated.wav")
    let seg2 = audioDir.appendingPathComponent("seg2.wav")

    var seg1Data = AudioCheck.header(dataBytes: 640)
    var sample1 = UInt16(0x0100).littleEndian
    for _ in 0..<(640 / 2) {
        withUnsafeBytes(of: &sample1) { seg1Data.append(contentsOf: $0) }
    }
    try seg1Data.write(to: seg1)

    try Data(repeating: 0xAA, count: 12).write(to: truncated)

    var seg2Data = AudioCheck.header(dataBytes: 320)
    var sample2 = UInt16(0x0200).littleEndian
    for _ in 0..<(320 / 2) {
        withUnsafeBytes(of: &sample2) { seg2Data.append(contentsOf: $0) }
    }
    try seg2Data.write(to: seg2)

    let outWAV = try NoteExporter.exportConcatenatedWAV(
        from: [seg1, missing, truncated, seg2],
        title: "Lecture / Part 1:2",
        date: fixedDate
    )
    expect(!outWAV.lastPathComponent.contains("/") && !outWAV.lastPathComponent.contains(":"), "WAV filename sanitizes '/' and ':' cleanly")
    expectEqual(outWAV.pathExtension, "wav", "Concatenated WAV has .wav extension")

    let wavBytes = try Data(contentsOf: outWAV)
    expectEqual(wavBytes.count, 44 + 640 + 320, "Concatenated WAV byte count equals 44 + 640 + 320 == 1004")

    let riffSize = wavBytes.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    let dataSize = wavBytes.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    expectEqual(riffSize, 996, "WAV RIFF chunk size at byte offset 4 equals 36 + 960 == 996")
    expectEqual(dataSize, 960, "WAV data chunk size at byte offset 40 equals 960")
}

// MARK: - 7. Task 9: Responsive `shouldUseSplitLayout` Trait Matrix & `PendingNavCommand` Consumption

@MainActor
private func testResponsiveSplitLayoutAndPendingNavConsumption() async throws {
    // 7a. All 4 (horizontal, vertical) trait pairs
    // iPhone portrait (compact x regular) -> false
    expectEqual(
        ContentView.shouldUseSplitLayout(horizontal: .compact, vertical: .regular),
        false,
        "Portrait iPhone uses compact stack"
    )
    // iPhone standard landscape (compact x compact) -> false
    expectEqual(
        ContentView.shouldUseSplitLayout(horizontal: .compact, vertical: .compact),
        false,
        "Landscape iPhone uses compact stack"
    )
    // iPhone Plus / Pro Max landscape (regular x compact) -> MUST BE FALSE so open editors & UndoManager never unmount!
    expectEqual(
        ContentView.shouldUseSplitLayout(horizontal: .regular, vertical: .compact),
        false,
        "Pro Max landscape stays on compact hierarchy"
    )
    // Unfolded Duo / iPad (regular x regular) -> true
    expectEqual(
        ContentView.shouldUseSplitLayout(horizontal: .regular, vertical: .regular),
        true,
        "Unfolded Duo uses NavigationSplitView"
    )

    expectEqual(NotesView.shouldUseSplitLayout(horizontal: .regular, vertical: .compact), false, "NotesView inhibits split on Pro Max landscape")
    expectEqual(MailView.shouldUseSplitLayout(horizontal: .regular, vertical: .compact), false, "MailView inhibits split on Pro Max landscape")
    expectEqual(NavigationPlacesView.shouldUseSplitLayout(horizontal: .regular, vertical: .compact), false, "NavigationPlacesView inhibits split on Pro Max landscape")

    // 7b. NavigationPlacesView PendingNavCommand inbox consumption (expired vs connected vs preview/disconnected)
    let suiteName = "joat.test.nav.inbox.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: suiteName)!
    defer { suite.removePersistentDomain(forName: suiteName) }

    let link = DummyPluginLink()
    let nav = Navigation(link: link, defaults: suite)
    let now = Date()

    // Case 1: Expired (> 60 s) command -> cleared, 0 places saved, 0 routes started
    let expiredCmd = PendingNavCommand(
        id: "cmd-expired-01",
        createdAt: now.addingTimeInterval(-75),
        action: .startOnGlasses,
        label: "Ferry Building",
        address: "1 Ferry Building, San Francisco, CA",
        point: NavPoint(37.7955, -122.3937),
        rawQuery: "Ferry Building",
        mode: "walking",
        alsoSavePlaceName: "ShouldNotSave"
    )
    suite.set(try JSONEncoder().encode(expiredCmd), forKey: SharedNavConfig.pendingCommandKey)
    let expiredOutcome = await NavigationPlacesView.consumePendingCommand(from: suite, navigation: nav, now: now)
    expectEqual(expiredOutcome?.wasExpired, true, "Expired >60s PendingNavCommand flagged expired")
    expect(suite.data(forKey: SharedNavConfig.pendingCommandKey) == nil, "Expired PendingNavCommand removed from defaults")
    expectEqual(nav.places.count, 0, "Expired PendingNavCommand does not upsert saved place")
    expectEqual(nav.active, false, "Expired PendingNavCommand does not start navigation")

    // Case 2: Disconnected glasses -> clears pendingCommandKey, saves optional place, selects candidate for preview without failing
    nav.isPluginConnected = { false }
    let previewCmd = PendingNavCommand(
        id: "cmd-preview-02",
        createdAt: now.addingTimeInterval(-5),
        action: .startOnGlasses,
        label: "Blue Bottle Coffee",
        address: "66 Mint St, San Francisco, CA",
        point: NavPoint(37.7825, -122.4077),
        rawQuery: "Blue Bottle Coffee",
        mode: "cycling",
        alsoSavePlaceName: "Coffee HQ"
    )
    suite.set(try JSONEncoder().encode(previewCmd), forKey: SharedNavConfig.pendingCommandKey)
    let previewOutcome = await NavigationPlacesView.consumePendingCommand(from: suite, navigation: nav, now: now)
    expectEqual(previewOutcome?.wasExpired, false, "Fresh PendingNavCommand consumed")
    expect(suite.data(forKey: SharedNavConfig.pendingCommandKey) == nil, "Consumed PendingNavCommand cleared from defaults")
    expectEqual(nav.places.first?.name, "Coffee HQ", "alsoSavePlaceName upserts SavedPlace on consumption")
    expectEqual(previewOutcome?.mode, "cycling", "Consumed command normalizes mode to cycling")
    expectEqual(previewOutcome?.candidate?.label, "Blue Bottle Coffee", "Consumed command resolves NavCandidate from pre-geocoded point")
    expectEqual(previewOutcome?.attemptedGlassesStart, false, "Does not call startFromPhone when glasses are disconnected")

    // Case 3: Connected glasses + fallback query resolver when cmd.point == nil
    nav.isPluginConnected = { true }
    let connectedCmd = PendingNavCommand(
        id: "cmd-live-03",
        createdAt: now.addingTimeInterval(-2),
        action: .startOnGlasses,
        label: "",
        address: "",
        point: nil,
        rawQuery: "Coit Tower, San Francisco",
        mode: "driving",
        alsoSavePlaceName: nil
    )
    suite.set(try JSONEncoder().encode(connectedCmd), forKey: SharedNavConfig.pendingCommandKey)
    let connectedOutcome = await NavigationPlacesView.consumePendingCommand(
        from: suite,
        navigation: nav,
        resolveFallbackQuery: { query in
            NavCandidate(
                choiceId: "resolved-coit",
                label: "Coit Tower",
                address: query,
                point: NavPoint(37.8024, -122.4058)
            )
        },
        now: now
    )
    expectEqual(connectedOutcome?.candidate?.label, "Coit Tower", "Fallback query resolver populates NavCandidate when cmd.point is nil")
    expectEqual(connectedOutcome?.mode, "driving", "Connected command sets driving mode")
    expect(suite.string(forKey: SharedNavConfig.preferredModeKey) == nil, "One shared trip's mode never overwrites the Default Travel Mode setting")
    expectEqual(connectedOutcome?.attemptedGlassesStart, true, "Connected .startOnGlasses command invokes navigation.startFromPhone")
    nav.stopFromPhone()
}

// MARK: - 8. Wave 2B Reviewer Regressions (#165): Responder Undo Forwarding, Split Template, Dismantled Settle, & Odd-Byte WAV Alignment

@MainActor
private func testReviewerRegressions165() async throws {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent("joat_rev165_\(UUID().uuidString)", isDirectory: true)
    let pagesDir = rootDir.appendingPathComponent("pages", isDirectory: true)
    let audioDir = rootDir.appendingPathComponent("audio", isDirectory: true)
    try fm.createDirectory(at: pagesDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
    let prevOverride = PageStore.directoryOverride
    let prevTemplate = JOATSettings.shared.notes.defaultPaperTemplate
    let prevAutoSum = JOATSettings.shared.notes.autoSummarizeOnSave
    let prevEngine = JOATSettings.shared.ai.engineChoice
    PageStore.directoryOverride = pagesDir
    defer {
        JOATSettings.shared.ai.engineChoice = prevEngine
        JOATSettings.shared.notes.autoSummarizeOnSave = prevAutoSum
        JOATSettings.shared.notes.defaultPaperTemplate = prevTemplate
        PageStore.directoryOverride = prevOverride
        try? fm.removeItem(at: rootDir)
    }

    // 8a. Responder-chain & PKToolPicker Undo/Redo via page.canvas.undoManager and page.textView.undoManager
    let controller = PageEditorController(noteId: "rev165-undo", typedText: "", drawing: PKDrawing(), template: .ruled)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let page = PageView(controller: controller)
    page.frame = window.bounds
    window.addSubview(page)
    page.layoutIfNeeded()

    // Chronological edits: 1. Type text -> 2. Draw PKStroke -> 3. Insert floating image
    page.textView.text = "First typed line"
    page.textViewDidChange(page.textView)
    let stroke = makeSampleStroke(from: CGPoint(x: 50, y: 90), to: CGPoint(x: 200, y: 120))
    page.canvas.drawing = PKDrawing(strokes: [stroke])
    page.canvasViewDrawingDidChange(page.canvas)
    controller.insertImages(
        [makeSolidImage(size: CGSize(width: 240, height: 140), color: .systemPurple)],
        visibleCanvasRect: CGRect(x: 0, y: 0, width: 390, height: 600)
    )
    expectEqual(controller.images.count, 1, "Image present before responder undo")
    expectEqual(controller.drawing.strokes.count, 1, "Stroke present before responder undo")
    expectEqual(controller.typedText, "First typed line", "Typed text present before responder undo")

    // Undo via canvas.undoManager (as PKToolPicker / 3-finger swipe invokes while canvas is firstResponder)
    expectEqual(page.canvas.undoManager?.canUndo, true, "canvas.undoManager exposes controller.canUndo")
    page.canvas.undoManager?.undo()
    expectEqual(controller.images.count, 0, "canvas.undoManager.undo() undoes newer floating image first in chronological order")
    expectEqual(controller.drawing.strokes.count, 1, "Stroke untouched when newer image is undone")
    expectEqual(controller.canRedo, true, "controller.canRedo preserved after canvas.undoManager.undo()")
    expectEqual(page.canvas.undoManager?.canRedo, true, "canvas.undoManager.canRedo preserved")

    // Undo #2 via textView.undoManager (as Cmd+Z / 3-finger swipe invokes while textView is firstResponder)
    page.textView.undoManager?.undo()
    expectEqual(controller.drawing.strokes.count, 0, "textView.undoManager.undo() undoes PKStroke second in chronological order")
    expectEqual(page.canvas.drawing.strokes.count, 0, "PKCanvasView updated without re-registering forward edit")
    expectEqual(controller.canRedo, true, "controller.canRedo still true after undoing stroke")

    // Undo #3 via textView.undoManager -> reverts typed text
    page.textView.undoManager?.undo()
    expectEqual(controller.typedText, "", "Third responder undo reverts typed text")
    expectEqual(page.textView.text, "", "UITextView reflects undone text")
    expectEqual(controller.canRedo, true, "controller.canRedo still true after undoing text")

    // Redo via canvas.undoManager -> restores typed text in forward chronological order
    page.canvas.undoManager?.redo()
    expectEqual(controller.typedText, "First typed line", "canvas.undoManager.redo() restores typed text")
    expectEqual(page.textView.text, "First typed line", "UITextView reflects redone text")

    page.discardDraft()
    page.removeFromSuperview()

    // 8b. Split-View "New Page" honors JOATSettings.shared.notes.defaultPaperTemplate
    let link = DummyPluginLink()
    let hud = Hud(link: link)
    let qn = QuickNotes(link: link, hud: hud, directory: rootDir)
    JOATSettings.shared.notes.defaultPaperTemplate = PaperTemplate.squareGrid.rawValue
    let createdSplitPageId = NotesView.createBlankPageUsingDefaultTemplate(
        quickNotes: qn,
        notesSettings: JOATSettings.shared.notes
    )
    expectEqual(
        qn.savedNotes.first(where: { $0.id == createdSplitPageId })?.paperTemplate,
        PaperTemplate.squareGrid.rawValue,
        "Split-View New Page honors JOATSettings.shared.notes.defaultPaperTemplate"
    )

    let prevAutoSave = JOATSettings.shared.notes.autoSavePages
    defer { JOATSettings.shared.notes.autoSavePages = prevAutoSave }
    JOATSettings.shared.notes.autoSavePages = true

    // 8c. Split-View page switch settle fallback when PageCanvas.dismantleUIView nil-outs weak handle.view
    let emptyId = qn.createBlankPage(paperTemplate: PaperTemplate.dotGrid.rawValue)
    let emptyController = PageEditorController(noteId: emptyId, typedText: "", drawing: PKDrawing(), template: .dotGrid, quickNotes: qn)
    let weakHandle = PageHandle()
    autoreleasepool {
        let ephemeralView = PageView(controller: emptyController, quickNotes: qn)
        ephemeralView.shouldCleanupEmptyOnClose = true
        weakHandle.view = ephemeralView
        PageCanvas.dismantleUIView(ephemeralView, coordinator: ())
    }
    expect(weakHandle.view == nil, "PageHandle.view is nil after PageView is dismantled and deallocated")
    let emptySettleResult = emptyController.settleClose(
        shouldCleanupEmpty: true,
        userRenamedTitle: false,
        quickNotes: qn
    )
    expect(emptySettleResult == nil, "Controller settleClose returns nil for untouched blank page")
    expect(
        !qn.savedNotes.contains(where: { $0.id == emptyId }),
        "Controller settleClose deletes untouched blank page even after handle.view becomes nil"
    )

    let urlConfig = URLSessionConfiguration.ephemeral
    urlConfig.protocolClasses = [CountingURLProtocol.self]
    qn.macLink = MacLink(
        config: MacLink.Config(url: "https://mac-mini.example.ts.net/agent", token: "tok"),
        session: URLSession(configuration: urlConfig)
    )
    JOATSettings.shared.ai.engineChoice = .mac
    JOATSettings.shared.notes.autoSummarizeOnSave = true
    CountingURLProtocol.requestCount = 0

    let dirtyId = qn.createBlankPage(paperTemplate: PaperTemplate.ruled.rawValue)
    let dirtyController = PageEditorController(noteId: dirtyId, typedText: "", drawing: PKDrawing(), template: .ruled, quickNotes: qn)
    let dirtyHandle = PageHandle()
    autoreleasepool {
        let ephemeralView = PageView(controller: dirtyController, quickNotes: qn)
        dirtyHandle.view = ephemeralView
        dirtyController.updateTypedText("Split-view notes typed before switching sidebar selection")
        PageCanvas.dismantleUIView(ephemeralView, coordinator: ())
    }
    expect(dirtyHandle.view == nil, "Dirty PageView deallocated after dismantleUIView")
    _ = dirtyController.settleClose(
        shouldCleanupEmpty: true,
        userRenamedTitle: false,
        quickNotes: qn
    )
    for _ in 0..<40 where (qn.savedNotes.first(where: { $0.id == dirtyId })?.summary) == nil {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expect(CountingURLProtocol.requestCount >= 1, "Controller settleClose triggers post-close AI summary when handle.view is nil")

    // 8d. Odd-byte mid-sample truncated WAV segment preserves 2-byte Int16 alignment for subsequent segments
    let oddSeg = audioDir.appendingPathComponent("odd.wav")
    let alignedSeg = audioDir.appendingPathComponent("aligned.wav")

    var oddBytes = AudioCheck.header(dataBytes: 17)
    var sA = UInt16(0x1234).littleEndian
    for _ in 0..<8 {
        withUnsafeBytes(of: &sA) { oddBytes.append(contentsOf: $0) }
    }
    oddBytes.append(0xFF) // 17th dangling half-sample byte!
    try oddBytes.write(to: oddSeg)

    var alignedBytes = AudioCheck.header(dataBytes: 4)
    var sB = UInt16(0x5678).littleEndian
    for _ in 0..<2 {
        withUnsafeBytes(of: &sB) { alignedBytes.append(contentsOf: $0) }
    }
    try alignedBytes.write(to: alignedSeg)

    let alignedOutURL = try NoteExporter.exportConcatenatedWAV(
        from: [oddSeg, alignedSeg],
        title: "Odd Segment Alignment",
        date: Date(timeIntervalSince1970: 1_765_300_000)
    )
    let outData = try Data(contentsOf: alignedOutURL)
    expectEqual(outData.count, 44 + 16 + 4, "Odd trailing byte stripped so total WAV size is 44 + 16 + 4 == 64")
    let secondSegSample0 = outData.subdata(in: 60..<62).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
    let secondSegSample1 = outData.subdata(in: 62..<64).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
    expectEqual(secondSegSample0, 0x5678, "First Int16 sample of segment 2 remains 2-byte aligned (0x5678)")
    expectEqual(secondSegSample1, 0x5678, "Second Int16 sample of segment 2 remains 2-byte aligned (0x5678)")
}

// MARK: - Runner

let sema = DispatchSemaphore(value: 0)
Task { @MainActor in
    testPureNotesInsightsRules()
    testLegacyPageAndDraftMigration()
    test2DCanvasFloatingImagesAndUnifiedUndo()
    testEmptyDrawingPreservationRotationUndoAndZoomOutGuard()
    await testZeroMidEditTokenBurnAndCompositeOCRTiles()
    do {
        try testNoteClipboardAndMultiFormatExporter()
        try await testResponsiveSplitLayoutAndPendingNavConsumption()
        try await testReviewerRegressions165()
    } catch {
        fputs("FAIL: unexpected error in Task 8/9/165 tests: \(error)\n", stderr)
        exit(1)
    }
    print("test_notes_insights: \(passed) assertions passed")
    sema.signal()
}
while sema.wait(timeout: .now() + 0.02) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
#endif
