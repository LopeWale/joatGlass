import XCTest
import Combine
import PencilKit
@testable import JOATBrain

@MainActor
final class NotebookEditingTests: XCTestCase {
    private final class OfflineLink: PluginLink {
        func send(_ message: [String: Any]) {}
    }

    private func page(_ text: String = "", ink: Bool = false, width: CGFloat = 390) -> PageView {
        let points = [CGPoint(x: 36, y: 42), CGPoint(x: 250, y: 150), CGPoint(x: 470, y: 224)]
        let path = PKStrokePath(controlPoints: points.enumerated().map { i, point in
            PKStrokePoint(location: point, timeOffset: Double(i) / 10, size: CGSize(width: 6, height: 6),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: Date())
        let drawing = PKDrawing(strokes: ink ? [PKStroke(ink: PKInk(.pen, color: .black), path: path)] : [])
        let controller = PageEditorController(typedText: text, drawing: drawing, images: [],
                                               canvasSize: CGSize(width: 1224, height: 1584))
        let view = PageView(controller: controller)
        view.frame = CGRect(x: 0, y: 0, width: width, height: 540)
        view.layoutIfNeeded()
        view.writing = false
        return view
    }

    func testTypeReceivesTouchesOnEmptyPaperAndOverText() {
        let view = page("Top\nMiddle\nBottom")
        for y in [40, 90, 420] {
            let hit = view.contentContainer.hitTest(CGPoint(x: 50, y: y), with: nil)
            XCTAssertTrue(hit === view.textView || hit?.isDescendant(of: view.textView) == true)
        }
        view.writing = true
        let hit = view.contentContainer.hitTest(CGPoint(x: 50, y: 40), with: nil)
        XCTAssertTrue(hit === view.canvas || hit?.isDescendant(of: view.canvas) == true)
    }

    func testWritingAndTypingDoNotCompeteWithPan() {
        let view = page(ink: true)
        view.writing = true
        view.setZoomScale(view.fitWidthScale)
        XCTAssertEqual(view.canvas.drawingPolicy, .anyInput)
        XCTAssertEqual(view.scrollView.panGestureRecognizer.minimumNumberOfTouches, 2)
        view.setZoomScale(view.fitWidthScale * 0.5)
        XCTAssertEqual(view.canvas.drawingPolicy, .pencilOnly)
        XCTAssertEqual(view.scrollView.panGestureRecognizer.minimumNumberOfTouches, 1)
        view.writing = false
        view.setZoomScale(view.fitWidthScale)
        XCTAssertEqual(view.scrollView.panGestureRecognizer.minimumNumberOfTouches, 1)
        view.writing = true
        XCTAssertFalse(view.canvas.isHidden)
    }

    func testToolbarPasteReplacesUnicodeSelectionAndRestoresCaretOnUndo() {
        let initial = "A 🌍 before replace after"
        let view = page(initial)
        let selection = (initial as NSString).range(of: "replace")
        view.textView.selectedRange = selection
        view.insert(images: [], text: "🥝\nB")
        XCTAssertEqual(view.typedText, "A 🌍 before 🥝\nB after")
        let after = NSRange(location: selection.location + 4, length: 0)
        XCTAssertEqual(view.textView.selectedRange, after)
        view.performUndo()
        XCTAssertEqual(view.typedText, initial)
        XCTAssertEqual(view.textView.selectedRange, selection)
        view.performRedo()
        XCTAssertEqual(view.textView.selectedRange, after)
    }

    func testWritingThenPastingAndReopeningOldMixedPage() {
        let view = page(ink: true)
        view.writing = true
        let drawing = view.currentDrawing
        view.insert(images: [], text: "Heading\nLine two")
        XCTAssertFalse(view.writing)
        XCTAssertEqual(view.currentDrawing, drawing)
        for page in [view, page("Existing paste", ink: true)] {
            let first = page.textView.caretRect(for: page.textView.beginningOfDocument)
            XCTAssertGreaterThan(page.textView.convert(first, to: page.contentContainer).minY,
                                 page.currentDrawing.bounds.maxY)
            XCTAssertLessThanOrEqual(page.textView.bounds.width - page.textView.textContainerInset.left
                - page.textView.textContainerInset.right, PageStore.unitWidth)
        }
    }

    func testScrolledWritePasteUsesVisiblePaperAndWidthChangeKeepsPosition() throws {
        let view = page(width: 390)
        view.writing = true
        view.setZoomScale(1)
        view.scrollView.contentOffset = CGPoint(x: 650, y: 810)
        let visible = view.visibleCanvasRect()
        view.insert(images: [], text: "Second sheet")
        let origin = try XCTUnwrap(view.controller.currentLayout.textOrigin)
        XCTAssertTrue(visible.contains(origin))
        view.writing = true
        let before = view.visibleCanvasRect().origin
        view.frame.size = CGSize(width: 540, height: 390)
        view.layoutIfNeeded()
        let after = view.visibleCanvasRect().origin
        XCTAssertEqual(after.x, before.x, accuracy: 1)
        XCTAssertEqual(after.y, before.y, accuracy: 1)
        XCTAssertEqual(view.controller.currentLayout.textOrigin, origin)
    }

    func testTapOnSecondSheetSurvivesZoomRotationSaveAndReload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = PageStore.directoryOverride
        PageStore.directoryOverride = root.appendingPathComponent("pages")
        defer {
            PageStore.directoryOverride = old
            try? FileManager.default.removeItem(at: root)
        }
        let link = OfflineLink()
        let notes = QuickNotes(link: link, hud: Hud(link: link), directory: root)
        let view = page(ink: true)
        view.setZoomScale(view.fitWidthScale * 1.6)
        let point = CGPoint(x: 706, y: 510)
        view.placeText(at: point)
        XCTAssertFalse(view.canUndo)
        XCTAssertTrue(view.typedText.isEmpty)
        let words = "\tPlan\t🌍\n  Keep indentation\n\n"
        view.insert(images: [], text: words)
        let origin = try XCTUnwrap(view.controller.currentLayout.textOrigin)
        XCTAssertEqual(origin.x, point.x, accuracy: 1)
        XCTAssertEqual(origin.y, point.y, accuracy: 18)
        view.frame.size = CGSize(width: 800, height: 310)
        view.layoutIfNeeded()
        view.controller.saveLocalToDisk(quickNotes: notes)
        let saved = try XCTUnwrap(notes.savedNotes.first { $0.id == view.pageId })
        XCTAssertEqual(saved.typed, words)
        let restored = PageEditorController(noteId: saved.id, typedText: saved.typed ?? "",
                                            drawing: PageStore.load(saved.id), quickNotes: notes)
        XCTAssertEqual(restored.currentLayout.textOrigin, origin)
        XCTAssertEqual(restored.drawing.strokes.count, 1)
        XCTAssertNotNil(PageStore.pagePreview(id: saved.id, typed: words))
        view.performUndo()
        XCTAssertNil(view.controller.currentLayout.textOrigin)
        view.performRedo()
        XCTAssertEqual(view.controller.currentLayout.textOrigin, origin)
    }

    func testLongPasteGrowsVerticallyAndPreservesSelectionDuringSync() {
        let view = page(ink: true)
        let words = String(repeating: "Column\tOne\tTwo\tThree\n", count: 175)
        view.insert(images: [], text: words)
        XCTAssertEqual(view.typedText, words)
        XCTAssertGreaterThan(view.controller.canvasSize.height, 1584)
        let end = view.textView.caretRect(for: view.textView.endOfDocument)
        XCTAssertLessThan(end.maxY, view.textView.bounds.maxY)
        let selection = NSRange(location: 2, length: 3)
        view.textView.selectedRange = selection
        view.controller.template = .dotGrid
        view.insert(images: [], text: "\u{FFFC}")
        XCTAssertEqual(view.textView.selectedRange, selection)
        XCTAssertEqual(view.typedText, words)
        view.performUndo()
        XCTAssertTrue(view.typedText.isEmpty)
    }

    func testNativeEditingThenPasteAtStartAndEnd() {
        let view = page("Middle")
        view.textView.selectedRange = NSRange(location: 0, length: 0)
        view.textView.onPasteText?("Start ")
        XCTAssertEqual(view.typedText, "Start Middle")
        view.textView.selectedRange = NSRange(location: view.typedText.utf16.count, length: 0)
        view.insert(images: [], text: " End")
        XCTAssertEqual(view.typedText, "Start Middle End")
        view.textView.text = "Edited"
        view.textViewDidChange(view.textView)
        XCTAssertEqual(view.typedText, "Edited")
        view.performUndo()
        XCTAssertEqual(view.typedText, "Start Middle End")
    }

    func testDelayedPasteCannotOverwriteANewerEdit() async throws {
        let view = page("Original")
        let rejected = expectation(description: "Delayed paste rejected")
        view.pasteItems([NSItemProvider(object: "Stale" as NSString)]) { _ in rejected.fulfill() }
        view.insert(images: [], text: "New")
        let expected = view.typedText
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertEqual(view.typedText, expected)
    }

    func testOrderedProvidersAndUnreadableClipboard() async {
        let view = page("top\nbottom")
        view.textView.selectedRange = NSRange(location: 4, length: 0)
        let delivered = expectation(description: "Paste providers in order")
        let observation = view.controller.$typedText.dropFirst().sink { _ in delivered.fulfill() }
        view.pasteItems(["alpha", "beta\n"].map { NSItemProvider(object: $0 as NSString) })
        await fulfillment(of: [delivered], timeout: 5)
        observation.cancel()
        XCTAssertEqual(view.typedText, "top\nalpha\nbeta\nbottom")
        let rejected = expectation(description: "Bad clipboard content rejected")
        view.pasteItems([NSItemProvider()]) { _ in rejected.fulfill() }
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertEqual(view.typedText, "top\nalpha\nbeta\nbottom")
    }

    func testUnreadableMixedClipboardDoesNotPartiallyReplaceSelection() {
        let view = page("Keep this")
        view.textView.selectedRange = NSRange(location: 0, length: 4)
        var failed = false
        view.pasteItems([NSItemProvider(object: "drop" as NSString), NSItemProvider()]) { _ in failed = true }
        XCTAssertTrue(failed)
        XCTAssertEqual(view.typedText, "Keep this")
    }

    func testDelayedNativePasteAfterClosingPageIsIgnored() async throws {
        let view = page("Keep this")
        view.textView.onPasteProviders?([NSItemProvider(object: "late" as NSString)])
        view.flushLocalOnDismantle()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(view.typedText, "Keep this")
    }

    func testBlankPaperCreatesIndependentBlocksAndReopeningKeepsEveryAnchor() throws {
        let view = page(ink: true)
        let ink = view.currentDrawing
        view.placeText(at: CGPoint(x: 35, y: 315))
        view.insert(images: [], text: "Same 🌍")
        let first = try XCTUnwrap(view.controller.activeBlock)
        view.placeText(at: CGPoint(x: 365, y: 315))
        XCTAssertEqual(view.typedText, first.text)
        XCTAssertTrue(view.textView.text.isEmpty)
        view.insert(images: [], text: first.text)
        let second = try XCTUnwrap(view.controller.activeBlock)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.origin.x, 365, accuracy: 1)
        XCTAssertEqual(second.origin.y, first.origin.y, accuracy: 1)
        view.placeText(at: CGPoint(x: 730, y: 1020))
        view.insert(images: [], text: "More\nlines\n")
        let third = try XCTUnwrap(view.controller.activeBlock)
        view.placeText(at: CGPoint(x: first.origin.x + 4, y: first.origin.y + 8))
        XCTAssertEqual(view.controller.activeID, first.id)
        view.textView.selectedRange = NSRange(location: 0, length: 4)
        view.insert(images: [], text: "Edited")
        XCTAssertEqual(view.typedText, "Edited 🌍\nSame 🌍\nMore\nlines\n")
        XCTAssertEqual(Array(view.controller.textBlocks.dropFirst()), [second, third])
        view.performUndo()
        XCTAssertEqual(view.controller.textBlocks, [first, second, third])
        view.performRedo()
        XCTAssertEqual(view.controller.activeID, first.id)
        XCTAssertEqual(view.currentDrawing, ink)
        let encoded = try JSONEncoder().encode(view.controller.currentLayout)
        let saved = try JSONDecoder().decode(CanvasPageLayout.self, from: encoded)
        XCTAssertEqual(saved.blocks(for: view.typedText, drawing: ink), view.controller.textBlocks)
        let appended = saved.blocks(for: view.typedText + "Append", drawing: ink)
        XCTAssertEqual(appended.last?.text, third.text + "Append")
        XCTAssertEqual(appended.first?.origin, first.origin)
    }

    func testCuttingOneBlockDoesNotDeleteNearbyTextOrLoseItsAnchor() throws {
        let view = page("Existing")
        view.placeText(at: CGPoint(x: 220, y: 245))
        view.insert(images: [], text: "Other")
        let anchor = try XCTUnwrap(view.controller.activeBlock?.origin)
        view.textView.text = ""
        view.textViewDidChange(view.textView)
        XCTAssertEqual(view.typedText, "Existing")
        view.insert(images: [], text: "Replacement")
        XCTAssertEqual(view.controller.activeBlock?.origin, anchor)
        XCTAssertEqual(view.typedText, "Existing\nReplacement")
        view.performUndo()
        view.performUndo()
        XCTAssertEqual(view.controller.activeText, "Other")
        XCTAssertEqual(view.typedText, "Existing\nOther")
    }

    func testLongPasteBetweenStrokesWrapsWithoutMovingFirstLine() throws {
        let above = Notebook.debugDrawing(["Earlier handwriting"], top: 75)
        let below = Notebook.debugDrawing(["Later handwriting"], top: 350)
        let drawing = PKDrawing(strokes: above.strokes + below.strokes)
        let controller = PageEditorController(drawing: drawing, images: [],
                                              canvasSize: CGSize(width: 1224, height: 1584))
        let view = PageView(controller: controller)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 510)
        view.layoutIfNeeded()
        view.writing = false
        view.placeText(at: CGPoint(x: 60, y: 185))
        view.insert(images: [], text: "First")
        let field = view.textView
        let initial = field.textContainerInset.top
        XCTAssertEqual(initial, 185, accuracy: 18)
        XCTAssertGreaterThan(initial, above.bounds.maxY)
        XCTAssertLessThan(initial + PageStore.pageFont.lineHeight, below.bounds.minY)
        view.insert(images: [], text: String(repeating: "\nnext row", count: 22))
        XCTAssertEqual(field.textContainerInset.top, initial, accuracy: 1)
        let scene = PageTextScene(blocks: controller.textBlocks, drawing: drawing, images: [])
        let run = try XCTUnwrap(scene.runs.first)
        XCTAssertEqual(run.block.origin.y, initial, accuracy: 1)
        XCTAssertTrue(run.lines.contains { $0.maxY > below.bounds.maxY })
        XCTAssertFalse(run.lines.contains { line in
            drawing.strokes.contains { line.intersects($0.renderBounds) }
        })
        view.performUndo()
        XCTAssertEqual(view.typedText, "First")
        XCTAssertEqual(field.textContainerInset.top, initial, accuracy: 1)
        XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))
        view.performRedo()
        XCTAssertEqual(field.textContainerInset.top, initial, accuracy: 1)
        XCTAssertEqual(field.selectedRange.location, view.typedText.utf16.count)
    }

    func testMixedPageGeometryAndNativeHitPosition() throws {
        let drawing = Notebook.debugDrawing(["Workshop notes", "Sketch the first layout"], top: 65)
        let controller = PageEditorController(drawing: drawing, images: [],
                                              canvasSize: CGSize(width: 1224, height: 1584))
        let view = PageView(controller: controller)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 510)
        view.layoutIfNeeded()
        view.insert(images: [], text: "Agenda\nFirst review\nFinal review\nNext steps\nCheck the updated version before the next meeting.")
        view.layoutIfNeeded()
        let field = view.textView
        let position = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 21))
        let caret = field.caretRect(for: position)
        let touch = CGPoint(x: caret.midX, y: caret.midY)
        let hit = try XCTUnwrap(field.closestPosition(to: touch))
        XCTAssertEqual(field.offset(from: field.beginningOfDocument, to: hit), 21)
        XCTAssertGreaterThan(caret.minY, drawing.bounds.maxY)
    }

    func testMixedPageInWindowAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = PageStore.directoryOverride
        PageStore.directoryOverride = root.appendingPathComponent("pages")
        let link = OfflineLink()
        let notes = QuickNotes(link: link, hud: Hud(link: link), directory: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        let drawing = Notebook.debugDrawing(["Workshop notes", "Sketch the first layout"], top: 65)
        let controller = PageEditorController(drawing: drawing, images: [], quickNotes: notes)
        let view = PageView(controller: controller, quickNotes: notes)
        view.frame = CGRect(x: 0, y: 80, width: 390, height: 470)
        host.view.addSubview(view)
        defer {
            view.flushLocalOnDismantle()
            view.removeFromSuperview()
            window.isHidden = true
            previous?.makeKeyAndVisible()
            PageStore.directoryOverride = old
            try? FileManager.default.removeItem(at: root)
        }
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(450))
        view.insert(images: [], text: "Agenda\nFirst review\nFinal review\nNext steps\nCheck the updated version before the next meeting.")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(view.textView.isFirstResponder)
        XCTAssertFalse(view.canvas.isUserInteractionEnabled)
        XCTAssertEqual(view.currentDrawing, drawing)
        func keep(_ image: UIImage, _ label: String) {
            let attachment = XCTAttachment(image: image)
            attachment.name = label
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        NSLog("Mixed page ready for simulator screenshot")
        try await Task.sleep(for: .milliseconds(1100))
        keep(UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }, "Window")
        controller.saveLocalToDisk()
        let note = try XCTUnwrap(notes.savedNotes.first)
        keep(try XCTUnwrap(PageStore.pagePreview(id: note.id, typed: note.typed ?? "")), "Preview")
        let url = try NoteExporter.exportVoiceNote(note, format: .pdf)
        let pdf = try XCTUnwrap(CGPDFDocument(url as CFURL))
        let paper = try XCTUnwrap(pdf.page(at: 1))
        let box = paper.getBoxRect(.mediaBox)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        keep(UIGraphicsImageRenderer(bounds: box, format: format).image { context in
            context.cgContext.translateBy(x: 0, y: box.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.drawPDFPage(paper)
        }, "PDF")
    }

    private func withNotes(_ body: (QuickNotes, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = PageStore.directoryOverride
        PageStore.directoryOverride = root.appendingPathComponent("pages")
        defer {
            PageStore.directoryOverride = old
            try? FileManager.default.removeItem(at: root)
        }
        let link = OfflineLink()
        try body(QuickNotes(link: link, hud: Hud(link: link), directory: root), root)
    }

    func testTrashCannotReceiveLateHandwriting() throws {
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Original", inkChanged: false)
            notes.softDeleteNote(id)
            notes.pageRead(id, handwriting: "Extra words", summarize: false)
            XCTAssertNil(notes.trashedVoiceNotes.first?.handwriting)
            notes.restoreNote(id)
            XCTAssertEqual(notes.savedNotes.first?.paragraphs, ["Original"])
        }
    }

    func testFailedPrepImportAndRetryKeepOnlyOneItem() throws {
        try withNotes { _, root in
            let prep = Prep(directory: root, aiEnabled: false)
            let id = prep.create(title: "Meeting")
            let file = root.appendingPathComponent("prep.json")
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("backup"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            XCTAssertFalse(prep.addText("First item", to: id))
            XCTAssertFalse(prep.addText("New folder", to: nil))
            XCTAssertEqual(prep.notes.count, 1)
            XCTAssertEqual(prep.activeId, id)
            XCTAssertTrue(prep.notes.first?.items.isEmpty == true)
            try FileManager.default.removeItem(at: file)
            XCTAssertTrue(prep.addText("First item", to: id))
            let reopened = Prep(directory: root, aiEnabled: false)
            XCTAssertEqual(reopened.notes.first?.items.map(\.text), ["First item"])
        }
    }

    func testPrepLateImportDoesNotCreateAnotherFolder() throws {
        try withNotes { _, root in
            let prep = Prep(directory: root, aiEnabled: false)
            let id = prep.create(title: "Meeting")
            prep.softDelete(id)
            prep.addText("Delayed imported document", to: id)
            XCTAssertTrue(prep.notes.isEmpty)
            prep.restore(id)
            XCTAssertEqual(prep.notes.count, 1)
            XCTAssertTrue(prep.notes.first?.items.isEmpty == true)
        }
    }

    func testClearingPageDoesNotKeepPrivateSummaryOffline() throws {
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Original", inkChanged: false)
            notes.debugSetInsights(id, summary: "Old", keyPoints: ["Old"], todos: ["Old"])
            notes.savePage(id: id, typed: "  Replacement", inkChanged: false)
            let edited = try XCTUnwrap(notes.savedNotes.first)
            for export in [NoteExporter.plainText(for: edited, includeCues: true),
                           NoteExporter.markdown(for: edited, includeCues: true)] {
                XCTAssertFalse(export.contains("Old"))
                XCTAssertTrue(export.contains("  Replacement"))
                XCTAssertEqual(export.components(separatedBy: "Replacement").count, 2)
            }
            notes.savePage(id: id, typed: "", inkChanged: false)
            let cleared = try XCTUnwrap(notes.savedNotes.first)
            XCTAssertNil(cleared.summary)
            XCTAssertTrue(cleared.keyPoints.isEmpty)
            XCTAssertTrue(cleared.todos.isEmpty)
            XCTAssertFalse(NoteExporter.markdown(for: cleared, includeCues: true).contains("Old"))
        }
    }

    func testGlassesAppendWhilePageIsOpenDoesNotReportFalseSuccess() throws {
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Original", inkChanged: false)
            notes.beginEditingPage(id)
            defer { notes.endEditingPage(id) }
            let result = notes.appendTextToNote(targetQuery: id, text: "From glasses")
            notes.savePage(id: id, typed: "Edited on phone", inkChanged: false)
            XCTAssertTrue(!result.ok || notes.savedNotes.first?.typed?.contains("From glasses") == true)
        }
    }

    func testQuickTextAndPageAppendKeepUserFormatting() throws {
        try withNotes { notes, _ in
            _ = notes.saveTextFromTool("Test")
            let id = try XCTUnwrap(notes.textNotes.first?.id)
            let body = "  Code\n\tLine two\n\n"
            notes.updateTextNote(id, text: body)
            XCTAssertEqual(notes.textNotes.first?.text, body)
            let page = notes.savePage(id: nil, typed: body, inkChanged: false)
            XCTAssertTrue(notes.appendTextToNote(targetQuery: page, text: "After").ok)
            XCTAssertEqual(notes.savedNotes.first?.typed, body + "After")
        }
    }

    func testMalformedOrEmptyRecordingCannotExportOrReusePreviousPlayer() throws {
        try withNotes { _, root in
            let bad = root.appendingPathComponent("bad.wav")
            let good = root.appendingPathComponent("good.wav")
            try (AudioCheck.header(dataBytes: 3200) + Data(count: 3200)).write(to: good)
            try Data(repeating: 7, count: 100).write(to: bad)
            let title = UUID().uuidString
            XCTAssertThrowsError(try NoteExporter.exportConcatenatedWAV(from: [bad], title: title))
            let player = NoteAudioPlayerModel()
            player.prepareIfNeeded(urls: [good], title: title, date: Date())
            XCTAssertGreaterThan(player.duration, 0)
            player.prepareIfNeeded(urls: [bad], title: title, date: Date())
            XCTAssertEqual(player.duration, 0)
            XCTAssertNil(player.preparedShareURL)
            try AudioCheck.header(dataBytes: 0).write(to: bad)
            XCTAssertThrowsError(try NoteExporter.exportConcatenatedWAV(from: [bad], title: title))
        }
    }

    func testLivePageAcceptsAppendThenKeepsUndoAndCaret() throws {
        let settings = JOATSettings.shared.notes
        let old = settings.autoSavePages
        settings.autoSavePages = true
        defer { settings.autoSavePages = old }
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Start", inkChanged: false)
            let controller = PageEditorController(noteId: id, typedText: "Start", quickNotes: notes)
            let view = PageView(controller: controller, quickNotes: notes)
            view.writing = false
            view.textView.selectedRange = NSRange(location: 0, length: 0)
            view.insert(images: [], text: "New ")
            let caret = view.textView.selectedRange
            XCTAssertTrue(notes.appendTextToNote(targetQuery: id, text: "From glasses").ok)
            XCTAssertEqual(view.typedText, "New Start\nFrom glasses")
            XCTAssertEqual(view.textView.selectedRange, caret)
            XCTAssertEqual(notes.savedNotes.first?.typed, view.typedText)
            view.performUndo()
            XCTAssertEqual(view.typedText, "New Start")
            view.flushLocalOnDismantle()
            XCTAssertFalse(notes.isEditingPage(id))
        }
    }

    func testInterruptedDictationPreservesInkOnlyPageAndRejoinsText() throws {
        try withNotes { notes, root in
            let id = notes.savePage(id: nil, typed: "", inkChanged: true)
            PageStore.save(Notebook.debugDrawing(["Keep ink"], top: 45), id)
            _ = notes.resumeSavedNote(id, hold: true)
            let link = OfflineLink()
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(reopened.savedNotes.first?.id, id)
            XCTAssertTrue(PageStore.hasInk(id))
            _ = reopened.saveTextFromTool("First")
            let textID = try XCTUnwrap(reopened.textNotes.first?.id)
            _ = reopened.resumeSavedNote(textID, hold: true)
            reopened.heard("Second", audioEnd: Date())
            let final = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(final.textNotes.first?.text, "First\nSecond")
            XCTAssertEqual(final.savedNotes.map(\.id), [id])
        }
    }

    func testDraftPreservesAppendsAndRejectsIncompatibleEdits() throws {
        try withNotes { notes, _ in
            _ = notes.saveTextFromTool("Original")
            let original = try XCTUnwrap(notes.textNotes.first)
            XCTAssertTrue(notes.appendTextToNote(targetQuery: original.id, text: "Spoken").ok)
            XCTAssertNil(notes.commitTextEdit(original, draft: "Edited"))
            XCTAssertEqual(notes.textNotes.first?.text, "Edited\nSpoken")
            XCTAssertNotNil(notes.commitTextEdit(original, draft: "Stale"))
            XCTAssertEqual(notes.textNotes.first?.text, "Edited\nSpoken")
        }
    }

    func testLastInkErasedWithoutVisionRemovesOldReading() throws {
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Typed", inkChanged: true)
            notes.pageRead(id, handwriting: "Old ink", summarize: false)
            let before = notes.artworkRevision[id, default: 0]
            notes.savePage(id: id, typed: "Typed", inkChanged: true, artworkCleared: true)
            let saved = try XCTUnwrap(notes.savedNotes.first)
            XCTAssertNotEqual(before, notes.artworkRevision[id, default: 0])
            XCTAssertEqual(saved.paragraphs, ["Typed"])
            XCTAssertEqual(saved.needsOCR, false)
        }
    }

    func testFailedStoreWriteDoesNotAcknowledgeOrDuplicateChanges() throws {
        try withNotes { notes, root in
            _ = notes.saveTextFromTool("Original")
            let original = try XCTUnwrap(notes.textNotes.first)
            let page = notes.savePage(id: nil, typed: "Before", inkChanged: false)
            let file = root.appendingPathComponent("quicknotes.json")
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("backup"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            XCTAssertNotNil(notes.commitTextEdit(original, draft: "Edited"))
            XCTAssertEqual(notes.textNotes.first?.text, "Original")
            XCTAssertFalse(notes.appendTextToNote(targetQuery: page, text: "After").ok)
            XCTAssertEqual(notes.savedNotes.first?.typed, "Before")
            _ = notes.saveTextFromTool("Another")
            XCTAssertEqual(notes.textNotes.count, 1)
            try FileManager.default.removeItem(at: file)
            XCTAssertNil(notes.commitTextEdit(original, draft: "Edited"))
            XCTAssertEqual(notes.textNotes.first?.text, "Edited")
        }
    }

    func testManualPageSavePersistsPreferenceIndependentlyOfAI() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = JOATSettings(defaults: defaults)
        XCTAssertTrue(first.notes.autoSavePages)
        first.notes.autoSummarizeOnSave = false
        first.notes.autoSavePages = false
        let reopened = JOATSettings(defaults: defaults)
        XCTAssertFalse(reopened.notes.autoSavePages)
        XCTAssertFalse(reopened.notes.autoSummarizeOnSave)
    }

    func testManualSaveKeepsDraftSeparateThroughCloseAndReopen() throws {
        let settings = JOATSettings.shared.notes
        let old = settings.autoSavePages
        settings.autoSavePages = false
        defer { settings.autoSavePages = old }
        try withNotes { notes, _ in
            let id = notes.savePage(id: nil, typed: "Before", inkChanged: false)
            let editor = PageEditorController(noteId: id, typedText: "After\n  ", drawing: Notebook.debugDrawing(["Ink"], top: 70),
                                              images: [], template: .dotGrid, inkChanged: true, unsaved: true, quickNotes: notes)
            let view = PageView(controller: editor, quickNotes: notes)
            _ = view.flushAutoSave(quickNotes: notes, quiet: true)
            XCTAssertFalse(notes.appendTextToNote(targetQuery: id, text: "late").ok)
            view.flushLocalOnDismantle()
            _ = editor.settleClose(shouldCleanupEmpty: false, userRenamedTitle: false, quickNotes: notes)
            XCTAssertEqual(notes.savedNotes.first?.typed, "Before")
            XCTAssertFalse(PageStore.hasInk(id))
            XCTAssertTrue(PageStore.hasPendingDraft(id))
            let next = PageEditorController(noteId: id, typedText: "Before", quickNotes: notes)
            XCTAssertEqual(next.typedText, "After\n  ")
            XCTAssertEqual(next.template, .dotGrid)
            XCTAssertFalse(next.drawing.strokes.isEmpty)
            next.saveLocalToDisk()
            XCTAssertTrue(PageStore.hasInk(id))
            XCTAssertFalse(PageStore.hasPendingDraft(id))
            XCTAssertEqual(notes.savedNotes.first?.typed, "After\n  ")
        }
    }

    func testLayoutFailureDuringQuietSaveAndNewerEdit() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = PageStore.directoryOverride
        PageStore.directoryOverride = root.appendingPathComponent("pages")
        defer { PageStore.directoryOverride = old; try? fm.removeItem(at: root) }
        let link = OfflineLink()
        let notes = QuickNotes(link: link, hud: Hud(link: link), directory: root)
        let editor = PageEditorController(typedText: "Text", drawing: PKDrawing(), images: [],
            canvasSize: CGSize(width: 1224, height: 1584), unsaved: true, quickNotes: notes)
        let file = PageStore.canvasURL(editor.noteId)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        editor.saveLocalToDisk(quiet: true)
        XCTAssertTrue(editor.localSaveDirty)
        for _ in 0..<100 where !editor.saveFailed { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(editor.saveFailed)
        XCTAssertTrue(editor.localSaveDirty)
        XCTAssertTrue(notes.savedNotes.isEmpty)
        try fm.removeItem(at: file)
        editor.saveLocalToDisk(quiet: true)
        editor.template = .dotGrid
        editor.saveLocalToDisk()
        await Task.yield()
        XCTAssertFalse(editor.saveFailed)
        XCTAssertFalse(editor.localSaveDirty)
        XCTAssertEqual(notes.savedNotes.first?.paperTemplate, PaperTemplate.dotGrid.rawValue)
    }

    func testLegacyDraftSurvivesMetadataFailureAndOtherPageClose() throws {
        try withNotes { notes, root in
            let fm = FileManager.default
            try fm.createDirectory(at: PageStore.directory, withIntermediateDirectories: true)
            let draft = PageStore.Draft(noteId: nil, typed: "  draft\n", inkChanged: true, updated: Date())
            try JSONEncoder().encode(draft).write(to: PageStore.draftURL)
            let jpg = PageStore.directory.appendingPathComponent("draft-photo.jpg")
            let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
                UIColor.green.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            }
            try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: jpg)
            let meta = root.appendingPathComponent("quicknotes.json")
            if fm.fileExists(atPath: meta.path) { try fm.removeItem(at: meta) }
            try fm.createDirectory(at: meta, withIntermediateDirectories: false)
            Notebook.recoverDraft(quickNotes: notes)
            let id = try XCTUnwrap(PageStore.readDraft()?.draft.noteId)
            XCTAssertTrue(fm.fileExists(atPath: jpg.path))
            XCTAssertTrue(notes.savedNotes.isEmpty)
            let other = PageEditorController(quickNotes: notes)
            _ = other.settleClose(shouldCleanupEmpty: true, userRenamedTitle: false, quickNotes: notes)
            XCTAssertTrue(fm.fileExists(atPath: PageStore.draftURL.path))
            try fm.removeItem(at: meta)
            Notebook.recoverDraft(quickNotes: notes)
            XCTAssertFalse(fm.fileExists(atPath: jpg.path))
            XCTAssertEqual(notes.savedNotes.map(\.id), [id])
            XCTAssertEqual(notes.savedNotes.first?.typed, "  draft\n")
            XCTAssertEqual(PageStore.imageNames(id), ["\(id)-photo.jpg"])
        }
    }

    func testDiskFailureLeavesPageRecoverableForRetry() throws {
        try withNotes { notes, root in
            let blocked = root.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            PageStore.directoryOverride = blocked
            let controller = PageEditorController(typedText: "Retry", drawing: Notebook.debugDrawing(["Ink"], top: 60),
                                                  images: [], unsaved: true, quickNotes: notes)
            controller.saveLocalToDisk()
            XCTAssertTrue(controller.saveFailed)
            PageStore.directoryOverride = root.appendingPathComponent("pages")
            controller.saveLocalToDisk()
            XCTAssertFalse(controller.saveFailed)
            XCTAssertTrue(PageStore.hasInk(controller.noteId))
            XCTAssertEqual(notes.savedNotes.first?.typed, "Retry")
        }
    }

    func testPagesWithoutAudioNeverPickUpUnrelatedVoiceRecording() throws {
        try withNotes { notes, root in
            notes.savePage(id: nil, typed: "Page", inkChanged: false)
            let file = root.appendingPathComponent("Note unrelated.wav")
            try (AudioCheck.header(dataBytes: 4) + Data(count: 4)).write(to: file)
            let note = try XCTUnwrap(notes.savedNotes.first)
            XCTAssertTrue(AudioCheck.matchingAudioURLs(for: note, folder: root).isEmpty)
        }
    }
}
