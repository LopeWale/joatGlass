import SwiftUI
import UIKit
import Combine
import PencilKit
import PhotosUI
import CryptoKit
import UniformTypeIdentifiers

/// JOAT Brain's 2D freeform Apple Pencil & keyboard notebook: expandable
/// `612 × 792 pt` US Letter stationery sheet tiles (`#FAF8F4`, up to `6 × 20`
/// sheets = `3,672 × 15,840 pt`) with per-page vector templates (`Ruled`,
/// `Dot Grid`, `Square Grid`, `Blank`), viewport-centered floating
/// `CanvasImageItem`s, one page-owned `UndoManager` unifying ink + typed text +
/// images across rotations, and zero mid-edit AI token burn (`[Write | Type] |
/// AI Summary | Save`).

// MARK: - Paper Templates & Input Mode

enum PaperTemplate: String, CaseIterable, Identifiable, Codable {
    case ruled
    case dotGrid
    case squareGrid
    case blank

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ruled: return "Ruled"
        case .dotGrid: return "Dot Grid"
        case .squareGrid: return "Square Grid"
        case .blank: return "Blank"
        }
    }

    var shortTitle: String {
        switch self {
        case .ruled: return "Ruled"
        case .dotGrid: return "Dots"
        case .squareGrid: return "Grid"
        case .blank: return "Blank"
        }
    }

    var icon: String {
        switch self {
        case .ruled: return "line.3.horizontal"
        case .dotGrid: return "circle.grid.3x3"
        case .squareGrid: return "squareshape.split.3x3"
        case .blank: return "doc"
        }
    }

    static func resolve(_ raw: String?, isLegacySaved: Bool = false) -> PaperTemplate {
        if let raw, let found = PaperTemplate(rawValue: raw) { return found }
        return isLegacySaved ? .blank : .ruled
    }
}

enum PageInputMode: String, CaseIterable, Identifiable, Codable, Equatable {
    case write
    case type

    var id: String { rawValue }
}

// MARK: - 2D Canvas Layout & Floating Image Persistence Schema (`<id>.canvas.json`)

struct CanvasImageItem: Identifiable, Codable, Equatable {
    var id: String
    var filename: String
    var frame: CGRect
    var zIndex: Int
    var rotation: Double = 0

    init(
        id: String = UUID().uuidString.lowercased(),
        filename: String,
        frame: CGRect,
        zIndex: Int,
        rotation: Double = 0
    ) {
        self.id = id
        self.filename = filename
        self.frame = frame
        self.zIndex = zIndex
        self.rotation = rotation
    }
}

struct CanvasPageLayout: Codable, Equatable {
    var version: Int = 1
    var canvasSize: CGSize
    var images: [CanvasImageItem]
    // Older pages have no anchor. Resolve those from the existing ink and photos.
    var textOrigin: CGPoint?
    var textBlocks: [PageTextPlacement]?

    init(
        version: Int = 1,
        canvasSize: CGSize = CGSize(width: PageStore.unitWidth, height: PageStore.unitHeight),
        images: [CanvasImageItem] = [],
        textOrigin: CGPoint? = nil
    ) {
        self.textOrigin = textOrigin
        self.version = version
        self.canvasSize = canvasSize
        self.images = images
    }
}

// Keep one searchable string in the note. Store the positions and UTF-16
// lengths of its individual blocks in the canvas, alongside ink and photos.
struct PageTextPlacement: Codable, Equatable {
    var id: UUID
    var origin: CGPoint
    var length: Int
    var flowOrder: Int
}

struct PageTextBlock: Equatable {
    var id = UUID()
    var origin: CGPoint
    var text: String
    var flowOrder = 0

    static func bounded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, point.x), PageStore.maxCanvasWidth - 48),
                y: min(max(0, point.y), PageStore.maxCanvasHeight - PageStore.pageFont.lineHeight))
    }

    var placement: PageTextPlacement {
        PageTextPlacement(id: id, origin: origin, length: text.utf16.count, flowOrder: flowOrder)
    }
}

extension CanvasPageLayout {
    func automaticOrigin(drawing: PKDrawing) -> CGPoint {
        let bottom = images.reduce(drawing.bounds.isEmpty ? 0 : drawing.bounds.maxY) { max($0, $1.frame.maxY) }
        return CGPoint(x: 25, y: max(20, bottom + 16))
    }

    func blocks(for text: String, drawing: PKDrawing) -> [PageTextBlock] {
        guard !text.isEmpty else { return [] }
        func legacy() -> [PageTextBlock] {
            [PageTextBlock(origin: PageTextBlock.bounded(textOrigin ?? automaticOrigin(drawing: drawing)), text: text)]
        }
        guard let placements = textBlocks, !placements.isEmpty else { return legacy() }
        let source = text as NSString
        var offset = 0
        var blocks: [PageTextBlock] = []
        var seen = Set<UUID>()
        for (index, placement) in placements.enumerated() {
            if index > 0 {
                guard offset < source.length, source.character(at: offset) == 10 else { return legacy() }
                offset += 1
            }
            guard seen.insert(placement.id).inserted, placement.length > 0,
                  placement.length <= source.length - offset else { return legacy() }
            // A plain-text append made while the page was closed belongs to its
            // last block. Never discard words if older metadata is incomplete.
            let count = index == placements.count - 1 ? source.length - offset : placement.length
            let range = NSRange(location: offset, length: count)
            let value = source.substring(with: range)
            blocks.append(PageTextBlock(id: placement.id, origin: PageTextBlock.bounded(placement.origin),
                                        text: value, flowOrder: placement.flowOrder))
            offset += count
        }
        guard blocks.map(\.text).joined(separator: "\n").utf16.elementsEqual(text.utf16) else { return legacy() }
        return blocks
    }
}

/// The live text view, inactive text, thumbnail and PDF use the same TextKit
/// geometry. Exclusions wrap individual lines rather than moving a whole block.
final class PageTextRun {
    let block: PageTextBlock
    let width: CGFloat
    let exclusions: [CGRect]
    let lines: [CGRect]
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()

    static func width(at x: CGFloat) -> CGFloat {
        let sheet = PageStore.unitWidth
        let edge = (floor(x / sheet) + 1) * sheet
        return min(PageStore.maxCanvasWidth - x, max(48, edge - x - 8))
    }

    static func exclusions(for block: PageTextBlock, avoiding obstacles: [CGRect]) -> [CGRect] {
        let origin = block.origin
        let column = CGRect(x: origin.x, y: origin.y, width: width(at: origin.x), height: PageStore.maxCanvasHeight)
        return obstacles.compactMap { rect in
            guard rect.intersects(column) else { return nil }
            return rect.offsetBy(dx: -origin.x, dy: -origin.y)
        }
    }

    init(_ block: PageTextBlock, avoiding obstacles: [CGRect]) {
        self.block = block
        let origin = block.origin
        let width = Self.width(at: origin.x)
        self.width = width
        let exclusions = Self.exclusions(for: block, avoiding: obstacles)
        self.exclusions = exclusions
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.exclusionPaths = exclusions.map { UIBezierPath(rect: $0) }
        let storage = NSTextStorage(string: block.text, attributes: PageStore.textAttributes)
        self.storage = storage
        let manager = self.manager
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        var lines: [CGRect] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            lines.append(CGRect(x: origin.x + used.minX, y: origin.y + used.minY,
                                width: max(2, used.width), height: used.height))
        }
        self.lines = lines
    }

    func draw() {
        manager.drawGlyphs(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs), at: block.origin)
    }
}

final class PageTextScene {
    let runs: [PageTextRun]
    let bounds: CGRect

    let blocks: [PageTextBlock]
    let ink: [CGRect]

    // A diagonal line, a box or a large loop must leave the blank paper
    // around its path usable. Follow long curves in short segments, using
    // PencilKit's transformed bounds directly for small pen marks.
    static func inkObstacles(_ drawing: PKDrawing) -> [CGRect] {
        var result: [CGRect] = []
        for stroke in drawing.strokes {
            let bounds = stroke.renderBounds
            guard !bounds.isEmpty else { continue }
            if min(bounds.width, bounds.height) < 34 {
                result.append(bounds.insetBy(dx: -3, dy: -3))
                continue
            }
            var previous: CGRect?
            func add(_ point: PKStrokePoint) {
                let size = point.size
                let mark = CGRect(x: point.location.x - size.width / 2, y: point.location.y - size.height / 2,
                                  width: max(1, size.width), height: max(1, size.height)).applying(stroke.transform)
                let segment = (previous ?? mark).union(mark).intersection(bounds)
                if !segment.isEmpty { result.append(segment.insetBy(dx: -4, dy: -4)) }
                previous = mark
            }
            for point in stroke.path.interpolatedPoints(by: .distance(8)) { add(point) }
            if let last = stroke.path.last { add(last) }
        }
        return result
    }

    init(blocks: [PageTextBlock], drawing: PKDrawing, images: [CanvasImageItem],
         cachedInk: [CGRect]? = nil, previous: PageTextScene? = nil) {
        ink = cachedInk ?? (blocks.isEmpty ? [] : Self.inkObstacles(drawing))
        var obstacles = images.map { $0.frame.insetBy(dx: -4, dy: -4) } + ink
        var runs: [PageTextRun] = []
        var bounds = CGRect.null
        // Keep the note's plain-text order independent of layout priority.
        // The most recently edited block wraps around previously placed text.
        let ordered = blocks.sorted { $0.flowOrder < $1.flowOrder }
        for block in ordered {
            let run: PageTextRun
            if let old = previous?.runs.first(where: { $0.block == block }),
               old.exclusions == PageTextRun.exclusions(for: block, avoiding: obstacles) {
                run = old
            } else {
                run = PageTextRun(block, avoiding: obstacles)
            }
            runs.append(run)
            for line in run.lines {
                obstacles.append(line.insetBy(dx: -3, dy: -2))
                bounds = bounds.union(line)
            }
        }
        self.blocks = blocks
        self.runs = runs
        self.bounds = bounds
    }

    func hit(at point: CGPoint) -> PageTextRun? {
        // Only occupied fragments count. Space to the right of a short line
        // or in a gap between two lines belongs to the paper.
        runs.last { run in run.lines.contains { $0.insetBy(dx: -4, dy: -1).contains(point) } }
    }

    func draw(except active: UUID? = nil) {
        for run in runs where run.block.id != active { run.draw() }
    }
}

private final class PageTextBackground: UIView {
    var scene: PageTextScene?
    var activeID: UUID?
    override func draw(_ rect: CGRect) {
        UIGraphicsGetCurrentContext()?.translateBy(x: -frame.minX, y: -frame.minY)
        scene?.draw(except: activeID)
    }
}

// MARK: - The Ink, Canvas Layout & Images on Disk (`PageStore`)

enum PageStore {
    static let unitWidth: CGFloat = 612
    static let unitHeight: CGFloat = 792
    static let maxHorizontalSheets: Int = 6     // 3,672 pt
    static let maxVerticalSheets: Int = 20      // 15,840 pt
    static let edgeExpansionThreshold: CGFloat = 96
    static let minImageDimension: CGFloat = 48

    static var maxCanvasWidth: CGFloat { CGFloat(maxHorizontalSheets) * unitWidth }
    static var maxCanvasHeight: CGFloat { CGFloat(maxVerticalSheets) * unitHeight }

    /// Warm ivory stationery (`#FAF8F4`).
    static let stationeryColor = UIColor(red: 0.980, green: 0.973, blue: 0.957, alpha: 1.0)
    private static let ioQueue = DispatchQueue(label: "com.joat.notebook.io", qos: .utility)

    /// Optional override used by isolated unit tests so Simulator `Documents/pages` stays untouched.
    nonisolated(unsafe) static var directoryOverride: URL?

    static var directory: URL {
        directoryOverride
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("pages")
    }

    struct PendingDraft: Codable {
        let text: String
        let drawing: Data
        let layout: CanvasPageLayout
        let template: PaperTemplate
        let visualChanged: Bool
    }

    static func pendingURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).unsaved.plist") }

    static func hasPendingDraft(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: pendingURL(id).path)
    }

    static func url(_ id: String) -> URL { directory.appendingPathComponent("\(id).drawing") }
    static func canvasURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).canvas.json") }
    static func richURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).page.json") }

    static func load(_ id: String) -> PKDrawing {
        guard let data = try? Data(contentsOf: url(id)) else { return PKDrawing() }
        do { return try PKDrawing(data: data) } catch {
            Log.add("notebook: page \(id.prefix(6)) ink unreadable: \(error)")
            return PKDrawing()
        }
    }

    /// Writes `drawing.dataRepresentation()` atomically even when `drawing.strokes.isEmpty`
    /// if `<id>.drawing` already exists on disk — never deleting `<id>.drawing` mid-session!
    @discardableResult
    static func save(_ drawing: PKDrawing, _ id: String) -> Bool {
        ioQueue.sync {} // Finish earlier autosaves before replacing or deleting their files.
        let target = url(id)
        let alreadyExists = FileManager.default.fileExists(atPath: target.path)
        if drawing.strokes.isEmpty && !alreadyExists {
            return true
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try drawing.dataRepresentation().write(
                to: target,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return true
        } catch {
            Log.add("notebook: ink not saved: \(error)")
            return false
        }
    }

    /// Non-blocking mid-edit ink persistence so Apple Pencil strokes never stall the main thread.
    static func saveAsync(_ drawing: PKDrawing, _ id: String, layout: CanvasPageLayout?,
                          completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        let targetDir = directory
        ioQueue.async {
            do {
                let target = targetDir.appendingPathComponent("\(id).drawing")
                let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                if !drawing.strokes.isEmpty || FileManager.default.fileExists(atPath: target.path) {
                    try drawing.dataRepresentation().write(to: target, options: options)
                }
                if let layout {
                    try JSONEncoder().encode(layout).write(
                        to: targetDir.appendingPathComponent("\(id).canvas.json"), options: options)
                }
                DispatchQueue.main.async { completion(true) }
            } catch {
                Log.add("notebook: autosave failed: \(error)")
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    static func hasInk(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: url(id).path) && !load(id).strokes.isEmpty
    }

    static func deleteFiles(_ id: String) {
        ioQueue.sync {} // Finish earlier autosaves before replacing or deleting their files.
        let fm = FileManager.default
        try? fm.removeItem(at: pendingURL(id))
        try? fm.removeItem(at: url(id))
        try? fm.removeItem(at: canvasURL(id))
        try? fm.removeItem(at: richURL(id))
        for file in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        where file.hasPrefix("\(id)-") && file.hasSuffix(".jpg") {
            try? fm.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    // MARK: Legacy `<id>.page.json` & New `<id>.canvas.json` Layout Persistence

    struct RichPage: Codable {
        struct Segment: Codable {
            var text: String?
            var image: String?

            init(text: String? = nil, image: String? = nil) {
                self.text = text
                self.image = image
            }
        }
        var segments: [Segment]

        init(segments: [Segment]) {
            self.segments = segments
        }
    }

    // 612 paper points scale down to about 360 on phones. Match the 28-point rules.
    static var pageFont: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 23))
    }

    static var textAttributes: [NSAttributedString.Key: Any] {
        [
            .font: pageFont,
            .foregroundColor: UIColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1.0),
        ]
    }

    /// Reads `<id>.canvas.json` first, falling back to legacy `<id>.page.json` when `<id>.canvas.json` does not yet exist.
    static func imageNames(_ id: String) -> [String] {
        let cURL = canvasURL(id)
        if FileManager.default.fileExists(atPath: cURL.path),
           let data = try? Data(contentsOf: cURL),
           let layout = try? JSONDecoder().decode(CanvasPageLayout.self, from: data) {
            return layout.images
                .sorted { ($0.zIndex, $0.id) < ($1.zIndex, $1.id) }
                .map(\.filename)
        }
        guard let data = try? Data(contentsOf: richURL(id)),
              let page = try? JSONDecoder().decode(RichPage.self, from: data) else { return [] }
        return page.segments.compactMap(\.image)
    }

    static func images(_ id: String) -> [UIImage] {
        imageNames(id).compactMap { UIImage(contentsOfFile: directory.appendingPathComponent($0).path) }
    }

    static func storeImage(_ image: UIImage, for id: String) -> String? {
        let prepared = scaled(image, longEdge: 2048)
        guard let jpeg = prepared.jpegData(compressionQuality: 0.85) else { return nil }
        let hash = SHA256.hash(data: jpeg).prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = "\(id)-\(hash).jpg"
        let target = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: target.path) {
                try jpeg.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            return name
        } catch {
            Log.add("notebook: floating image not saved: \(error)")
            return nil
        }
    }

    static func enclosingCanvasSize(
        drawing: PKDrawing,
        typedHeight: CGFloat = 0,
        images: [CanvasImageItem],
        minimumSize: CGSize = CGSize(width: unitWidth, height: unitHeight),
        margin: CGFloat = edgeExpansionThreshold
    ) -> CGSize {
        var reqW = max(unitWidth, minimumSize.width)
        var reqH = max(unitHeight, minimumSize.height)

        if !drawing.strokes.isEmpty {
            let b = drawing.bounds
            if !b.isNull && !b.isEmpty {
                reqW = max(reqW, b.maxX + margin)
                reqH = max(reqH, b.maxY + margin)
            }
        }
        if typedHeight > 0 {
            reqH = max(reqH, typedHeight + margin)
        }
        for item in images {
            reqW = max(reqW, item.frame.maxX + margin)
            reqH = max(reqH, item.frame.maxY + margin)
        }

        let sheetsX = min(maxHorizontalSheets, max(1, Int(ceil(reqW / unitWidth))))
        let sheetsY = min(maxVerticalSheets, max(1, Int(ceil(reqH / unitHeight))))
        return CGSize(width: CGFloat(sheetsX) * unitWidth, height: CGFloat(sheetsY) * unitHeight)
    }

    static func clampImageFrame(_ rect: CGRect) -> CGRect {
        let w = min(maxCanvasWidth, max(minImageDimension, rect.width))
        let h = min(maxCanvasHeight, max(minImageDimension, rect.height))
        let x = min(max(0, rect.origin.x), max(0, maxCanvasWidth - w))
        let y = min(max(0, rect.origin.y), max(0, maxCanvasHeight - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    @discardableResult
    static func saveCanvasLayout(_ layout: CanvasPageLayout, _ id: String) -> Bool {
        ioQueue.sync {} // Finish earlier autosaves before replacing or deleting their files.
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(layout)
            try data.write(
                to: canvasURL(id),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return true
        } catch {
            Log.add("notebook: canvas layout not saved: \(error)")
            return false
        }
    }

    /// Loads `<id>.canvas.json` or non-destructively migrates legacy `<id>.page.json`
    /// into stacked `CanvasImageItem`s (`x = 24, y = 24 + cumulativeHeight`), stripping
    /// `"\u{FFFC}"` from typed text and removing `<id>.page.json` ONLY after `<id>.canvas.json`
    /// write succeeds (preserving all `<id>-<hash>.jpg` files untouched).
    static func loadOrMigrateCanvasLayout(
        id: String,
        drawing: PKDrawing,
        fallbackTyped: String
    ) -> (layout: CanvasPageLayout, cleanedTyped: String, migratedLegacyRich: Bool) {
        let fm = FileManager.default
        let strippedFallback = fallbackTyped.replacingOccurrences(of: "\u{FFFC}", with: "")
        let cURL = canvasURL(id)

        if fm.fileExists(atPath: cURL.path),
           let data = try? Data(contentsOf: cURL),
           var existing = try? JSONDecoder().decode(CanvasPageLayout.self, from: data) {
            existing.canvasSize = enclosingCanvasSize(
                drawing: drawing,
                images: existing.images,
                minimumSize: existing.canvasSize,
                margin: 24
            )
            return (existing, strippedFallback, false)
        }

        let rURL = richURL(id)
        if fm.fileExists(atPath: rURL.path),
           let data = try? Data(contentsOf: rURL),
           let richPage = try? JSONDecoder().decode(RichPage.self, from: data) {
            let segmentText = richPage.segments
                .compactMap(\.text)
                .joined()
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .newlines)
            let resolvedTyped = segmentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? strippedFallback
                : segmentText

            var items: [CanvasImageItem] = []
            var cumulativeHeight: CGFloat = 0
            for (idx, filename) in richPage.segments.compactMap(\.image).enumerated() {
                let imgPath = directory.appendingPathComponent(filename).path
                let loaded = UIImage(contentsOfFile: imgPath)
                let itemSize = migratedImageSize(for: loaded)
                let frame = clampImageFrame(
                    CGRect(x: 24, y: 24 + cumulativeHeight, width: itemSize.width, height: itemSize.height)
                )
                items.append(CanvasImageItem(
                    id: UUID().uuidString.lowercased(),
                    filename: filename,
                    frame: frame,
                    zIndex: idx,
                    rotation: 0
                ))
                cumulativeHeight += frame.height + 16
            }

            let size = enclosingCanvasSize(
                drawing: drawing,
                images: items,
                minimumSize: CGSize(width: unitWidth, height: unitHeight),
                margin: 24
            )
            let layout = CanvasPageLayout(version: 1, canvasSize: size, images: items)
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoded = try JSONEncoder().encode(layout)
                try encoded.write(
                    to: cURL,
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
                try? fm.removeItem(at: rURL)
            } catch {
                Log.add("notebook: failed migrating legacy .page.json for \(id.prefix(6)): \(error)")
            }
            return (layout, resolvedTyped, true)
        }

        let defaultSize = enclosingCanvasSize(
            drawing: drawing,
            images: [],
            minimumSize: CGSize(width: unitWidth, height: unitHeight),
            margin: 24
        )
        return (CanvasPageLayout(version: 1, canvasSize: defaultSize, images: []), strippedFallback, false)
    }

    fileprivate static func migratedImageSize(for image: UIImage?) -> CGSize {
        guard let image, image.size.width > 0, image.size.height > 0 else {
            return CGSize(width: 320, height: 240)
        }
        let naturalW = image.size.width
        let w = max(minImageDimension, min(564, naturalW))
        let h = max(minImageDimension, (image.size.height * (w / naturalW)).rounded())
        return CGSize(width: w, height: h)
    }

    // MARK: Legacy Single-Draft Migration Support (`draft.json` -> `<resolvedId>.canvas.json`)

    struct Draft: Codable {
        var noteId: String?
        var typed: String
        var inkChanged: Bool
        var updated: Date

        init(noteId: String?, typed: String, inkChanged: Bool, updated: Date) {
            self.noteId = noteId
            self.typed = typed
            self.inkChanged = inkChanged
            self.updated = updated
        }
    }

    static let draftId = "draft"
    static var draftURL: URL { directory.appendingPathComponent("\(draftId).json") }

    static func readDraft() -> (draft: Draft, imageFiles: [String], segmentText: String?, drawing: PKDrawing)? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: draftURL),
              let draft = try? JSONDecoder().decode(Draft.self, from: data) else { return nil }

        var orderedFiles: [String] = []
        var segmentText: String?
        if fm.fileExists(atPath: richURL(draftId).path) {
            guard let richData = try? Data(contentsOf: richURL(draftId)),
                  let richPage = try? JSONDecoder().decode(RichPage.self, from: richData) else { return nil }
            let texts = richPage.segments.compactMap(\.text).joined()
            if !texts.isEmpty { segmentText = texts }
            for img in richPage.segments.compactMap(\.image) where !orderedFiles.contains(img) {
                orderedFiles.append(img)
            }
        }
        guard let files = try? fm.contentsOfDirectory(atPath: directory.path) else { return nil }
        let diskDraftImages = files
            .filter { $0.hasPrefix("\(draftId)-") && $0.hasSuffix(".jpg") }
            .sorted()
        for file in diskDraftImages where !orderedFiles.contains(file) {
            orderedFiles.append(file)
        }
        var drawing = PKDrawing()
        if fm.fileExists(atPath: url(draftId).path) {
            guard let data = try? Data(contentsOf: url(draftId)),
                  let decoded = try? PKDrawing(data: data) else { return nil }
            drawing = decoded
        }
        return (draft, orderedFiles, segmentText, drawing)
    }

    static func clearDraft() {
        let fm = FileManager.default
        for u in [draftURL, url(draftId), richURL(draftId), canvasURL(draftId)] {
            try? fm.removeItem(at: u)
        }
        for file in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        where file.hasPrefix("\(draftId)-") && file.hasSuffix(".jpg") {
            try? fm.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    // MARK: Item Provider Image / Text Extraction

    static func hasImage(_ provider: NSItemProvider) -> Bool {
        provider.canLoadObject(ofClass: UIImage.self)
            || provider.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: .image) == true }
    }

    enum Pasted {
        case image(UIImage)
        case text(String)
    }

    static func load(_ provider: NSItemProvider, preferText: Bool = false, completion: @escaping (Pasted?) -> Void) {
        // A clipboard item can advertise multiple representations. Try each
        // at most once, keeping the same provider and insertion request.
        enum Representation {
            case string, rtf, image, data(String)
        }
        var text: [Representation] = []
        if provider.canLoadObject(ofClass: String.self) { text.append(.string) }
        if provider.hasItemConformingToTypeIdentifier(UTType.rtf.identifier) { text.append(.rtf) }
        var images: [Representation] = []
        if provider.canLoadObject(ofClass: UIImage.self) { images.append(.image) }
        for type in provider.registeredTypeIdentifiers where UTType(type)?.conforms(to: .image) == true {
            images.append(.data(type))
        }
        func read(_ choices: ArraySlice<Representation>) {
            guard let next = choices.first else { completion(nil); return }
            func accept(_ string: String?) {
                let value = string?.replacingOccurrences(of: "\u{FFFC}", with: "") ?? ""
                if value.isEmpty { read(choices.dropFirst()) }
                else { completion(.text(value)) }
            }
            switch next {
            case .string:
                _ = provider.loadObject(ofClass: String.self) { string, _ in accept(string) }
            case .rtf:
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.rtf.identifier) { data, _ in
                    let rich = data.flatMap { try? NSAttributedString(data: $0,
                        options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) }
                    accept(rich?.string)
                }
            case .image:
                _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                    if let image = object as? UIImage { completion(.image(image)) }
                    else { read(choices.dropFirst()) }
                }
            case .data(let type):
                _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    if let image = data.flatMap(UIImage.init(data:)) { completion(.image(image)) }
                    else { read(choices.dropFirst()) }
                }
            }
        }
        read((preferText ? text + images : images + text)[...])
    }

    // MARK: Scaling, Previews & 2D Composite Vision OCR Tiles

    static func scaled(_ image: UIImage, longEdge: CGFloat) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let factor = min(1, longEdge / max(pixels.width, pixels.height, 1))
        if factor == 1, image.scale == 1 { return image }
        let size = CGSize(width: max(1, (pixels.width * factor).rounded()), height: max(1, (pixels.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func drawPhotos(_ layout: CanvasPageLayout, in cg: CGContext, clip: CGRect) {
        let sortedImages = layout.images.sorted { ($0.zIndex, $0.id) < ($1.zIndex, $1.id) }
        for item in sortedImages {
            guard item.frame.intersects(clip) else { continue }
            let imgPath = PageStore.directory.appendingPathComponent(item.filename).path
            guard let ui = UIImage(contentsOfFile: imgPath) else { continue }
            if abs(item.rotation) > 0.0001 {
                cg.saveGState()
                cg.translateBy(x: item.frame.midX, y: item.frame.midY)
                cg.rotate(by: CGFloat(item.rotation))
                ui.draw(in: CGRect(
                    x: -item.frame.width * 0.5,
                    y: -item.frame.height * 0.5,
                    width: item.frame.width,
                    height: item.frame.height
                ))
                cg.restoreGState()
            } else {
                ui.draw(in: item.frame)
            }
        }
    }

    /// Read-only preview. Never run legacy migration or OCR when scrolling the list.
    static func pagePreview(id: String, typed: String) -> UIImage? {
        let drawing = load(id)
        let layout = (try? Data(contentsOf: canvasURL(id))).flatMap {
            try? JSONDecoder().decode(CanvasPageLayout.self, from: $0)
        } ?? CanvasPageLayout()
        let scene = PageTextScene(blocks: layout.blocks(for: typed, drawing: drawing),
                                  drawing: drawing, images: layout.images)
        var crop = scene.bounds
        if !drawing.strokes.isEmpty { crop = crop.union(drawing.bounds) }
        for image in layout.images { crop = crop.union(image.frame) }
        guard !crop.isNull else { return images(id).first }
        crop = crop.insetBy(dx: -12, dy: -12)
        let scale = min(2, 840 / max(crop.width, crop.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            stationeryColor.setFill()
            context.fill(CGRect(origin: .zero, size: crop.size))
            let cg = context.cgContext
            cg.translateBy(x: -crop.minX, y: -crop.minY)
            drawPhotos(layout, in: cg, clip: crop)
            scene.draw()
            if !drawing.strokes.isEmpty {
                UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                    drawing.image(from: crop, scale: scale).draw(in: crop)
                }
            }
        }
    }

    /// Crisp ink thumbnail on warm `#FAF8F4` stationery for Notes cards and detail previews.
    static func preview(_ drawing: PKDrawing) -> UIImage? {
        guard !drawing.strokes.isEmpty else { return nil }
        let rect = drawing.bounds.insetBy(dx: -12, dy: -12)
        guard rect.width > 0, rect.height > 0 else { return nil }
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: rect, scale: 2)
        }
        guard let ink else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            stationeryColor.setFill()
            context.fill(CGRect(origin: .zero, size: rect.size))
            ink.draw(at: .zero)
        }
    }

    /// 2D Composite Vision OCR (`<= 1,200 × 1,560 pt` spatial tiles sorted top-to-bottom
    /// then left-to-right, skipping blank canvas regions, capped at `20` tiles).
    /// Renders pure white background + intersecting `CanvasImageItem` JPEGs in `zIndex`
    /// order + light-trait `PKDrawing` strokes, scaled to `<= 1,568 px` JPEG (`0.85`).
    static func compositeOCRTiles(
        drawing: PKDrawing,
        layout: CanvasPageLayout,
        pagesDirectory: URL = PageStore.directory
    ) -> [Data] {
        let strokeRects = drawing.strokes
            .map(\.renderBounds)
            .filter { !$0.isNull && !$0.isEmpty && $0.width > 0 && $0.height > 0 }
        let sortedImages = layout.images
            .filter { !$0.frame.isNull && !$0.frame.isEmpty && $0.frame.width > 0 && $0.frame.height > 0 }
            .sorted { ($0.zIndex, $0.id) < ($1.zIndex, $1.id) }
        let imageRects = sortedImages.map(\.frame)

        let allRects = strokeRects + imageRects
        guard !allRects.isEmpty else { return [] }

        let maxTileWidth: CGFloat = 1_200
        let maxTileHeight: CGFloat = 1_560

        var overallUnion = allRects[0]
        for r in allRects.dropFirst() {
            overallUnion = overallUnion.union(r)
        }
        let maxBoundW = max(layout.canvasSize.width, overallUnion.maxX + 24, unitWidth)
        let maxBoundH = max(layout.canvasSize.height, overallUnion.maxY + 24, unitHeight)
        let canvasBounds = CGRect(x: 0, y: 0, width: maxBoundW, height: maxBoundH)
        let occupiedBounds = overallUnion.insetBy(dx: -12, dy: -12).intersection(canvasBounds)
        guard !occupiedBounds.isNull && !occupiedBounds.isEmpty else { return [] }

        let cols = max(1, Int(ceil(occupiedBounds.width / maxTileWidth)))
        let rows = max(1, Int(ceil(occupiedBounds.height / maxTileHeight)))

        var tileRects: [CGRect] = []
        for row in 0..<rows {
            for col in 0..<cols {
                guard tileRects.count < 20 else { break }
                let cellX = occupiedBounds.minX + CGFloat(col) * maxTileWidth
                let cellY = occupiedBounds.minY + CGFloat(row) * maxTileHeight
                let cellW = min(maxTileWidth, occupiedBounds.maxX - cellX)
                let cellH = min(maxTileHeight, occupiedBounds.maxY - cellY)
                guard cellW > 0, cellH > 0 else { continue }
                let cellRect = CGRect(x: cellX, y: cellY, width: cellW, height: cellH)

                let intersecting = allRects.compactMap { r -> CGRect? in
                    let clipped = r.intersection(cellRect)
                    return (!clipped.isNull && !clipped.isEmpty) ? clipped : nil
                }
                guard let first = intersecting.first else { continue }

                var tight = intersecting.dropFirst().reduce(first) { $0.union($1) }
                tight = tight.insetBy(dx: -12, dy: -12).intersection(cellRect)
                if tight.width < 32 {
                    tight.size.width = min(maxTileWidth, max(tight.width, min(32, cellRect.width)))
                }
                if tight.height < 32 {
                    tight.size.height = min(maxTileHeight, max(tight.height, min(32, cellRect.height)))
                }
                if tight.width > 0 && tight.height > 0 {
                    tileRects.append(tight)
                }
            }
        }

        var loadedImages: [String: UIImage] = [:]
        for item in sortedImages where loadedImages[item.filename] == nil {
            let path = pagesDirectory.appendingPathComponent(item.filename).path
            if let ui = UIImage(contentsOfFile: path) {
                loadedImages[item.filename] = ui
            }
        }

        return tileRects.prefix(20).compactMap { tileRect in
            let longEdgePt = max(tileRect.width, tileRect.height, 1)
            let pixelScale = min(2.0, 1568.0 / longEdgePt)
            let targetW = max(1, min(1568, floor(tileRect.width * pixelScale)))
            let targetH = max(1, min(1568, floor(tileRect.height * pixelScale)))
            let targetSize = CGSize(width: targetW, height: targetH)
            let sx = targetW / tileRect.width
            let sy = targetH / tileRect.height

            var inkImage: UIImage?
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                inkImage = drawing.image(from: tileRect, scale: max(sx, sy))
            }

            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let composite = UIGraphicsImageRenderer(size: targetSize, format: format).image { rendererCtx in
                let cg = rendererCtx.cgContext
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: targetSize))

                cg.saveGState()
                cg.scaleBy(x: sx, y: sy)
                cg.translateBy(x: -tileRect.minX, y: -tileRect.minY)
                for item in sortedImages where item.frame.intersects(tileRect) {
                    guard let ui = loadedImages[item.filename] else { continue }
                    if abs(item.rotation) > 0.0001 {
                        cg.saveGState()
                        cg.translateBy(x: item.frame.midX, y: item.frame.midY)
                        cg.rotate(by: CGFloat(item.rotation))
                        ui.draw(in: CGRect(
                            x: -item.frame.width * 0.5,
                            y: -item.frame.height * 0.5,
                            width: item.frame.width,
                            height: item.frame.height
                        ))
                        cg.restoreGState()
                    } else {
                        ui.draw(in: item.frame)
                    }
                }
                cg.restoreGState()

                inkImage?.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            return composite.jpegData(compressionQuality: 0.85)
        }
    }

    /// Backwards-compatible ink tile helper delegating to `compositeOCRTiles`.
    static func pngTiles(_ drawing: PKDrawing) -> [Data] {
        let size = enclosingCanvasSize(drawing: drawing, images: [], margin: 24)
        return compositeOCRTiles(
            drawing: drawing,
            layout: CanvasPageLayout(canvasSize: size, images: [])
        )
    }
}

// MARK: - Plain-Text `PastingTextView` & Isolated `PKCanvasView`

/// Forwards UIKit responder-chain & `PKToolPicker` undo/redo actions (`canUndo`, `canRedo`,
/// `undo()`, `redo()`, `undoNestedGroup()`) directly to `PageEditorController`'s unified
/// chronological stack while keeping `super.groupsByEvent = true` (`super.levelsOfUndo = 1`)
/// so internal `PKCanvasView` / `NSTextStorage` `registerUndo` calls are harmlessly absorbed
/// without clobbering `controller.undoManager` or throwing grouping exceptions.
final class ResponderForwardingUndoManager: UndoManager {
    fileprivate weak var controller: PageEditorController?

    override init() {
        super.init()
        super.levelsOfUndo = 1
    }

    private func onMain<T>(_ fallback: T, _ body: @MainActor (PageEditorController) -> T) -> T {
        guard Thread.isMainThread else { return fallback }
        return MainActor.assumeIsolated {
            guard let controller else { return fallback }
            return body(controller)
        }
    }

    override var canUndo: Bool {
        onMain(false) { $0.undoManager.canUndo }
    }

    override var canRedo: Bool {
        onMain(false) { $0.undoManager.canRedo }
    }

    override var isUndoing: Bool {
        if super.isUndoing { return true }
        return onMain(false) { $0.undoManager.isUndoing }
    }

    override var isRedoing: Bool {
        if super.isRedoing { return true }
        return onMain(false) { $0.undoManager.isRedoing }
    }

    override var undoActionName: String {
        onMain("") { $0.undoManager.undoActionName }
    }

    override var redoActionName: String {
        onMain("") { $0.undoManager.redoActionName }
    }

    override func undo() {
        onMain(()) { $0.undo() }
    }

    override func undoNestedGroup() {
        onMain(()) { $0.undo() }
    }

    override func redo() {
        onMain(()) { $0.redo() }
    }

    override func removeAllActions() {
        super.removeAllActions()
    }

    override func removeAllActions(withTarget target: Any) {
        super.removeAllActions(withTarget: target)
    }
}

private final class UnifiedInkCanvasView: PKCanvasView {
    override var canBecomeFirstResponder: Bool { isUserInteractionEnabled && super.canBecomeFirstResponder }
    fileprivate var forwardingUndoManager = ResponderForwardingUndoManager()
    override var undoManager: UndoManager? { forwardingUndoManager }
}

final class PastingTextView: UITextView, UITextPasteDelegate {
    override var canBecomeFirstResponder: Bool { isUserInteractionEnabled && super.canBecomeFirstResponder }
    fileprivate var forwardingUndoManager = ResponderForwardingUndoManager()
    override var undoManager: UndoManager? { forwardingUndoManager }

    var acceptsTextTouch: ((CGPoint) -> Bool)?
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        // Leave blank paper to PageView. Otherwise UITextView snaps every touch
        // on the entire canvas to the nearest character in its current string.
        guard event?.type == .touches else { return true }
        return acceptsTextTouch?(point) ?? true
    }

    var onPasteProviders: (([NSItemProvider]) -> Void)?
    var onPasteImages: (([UIImage]) -> Void)?
    var onPasteText: ((String) -> Void)?

    func acceptImages() {
        let accepted = UIPasteConfiguration(forAccepting: UIImage.self)
        accepted.addTypeIdentifiers(forAccepting: NSString.self)
        accepted.acceptableTypeIdentifiers.append(UTType.rtf.identifier)
        pasteConfiguration = accepted
        pasteDelegate = self
    }

    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        transform item: any UITextPasteItem
    ) {
        let provider = item.itemProvider
        guard PageStore.hasImage(provider) else {
            item.setDefaultResult()
            return
        }
        PageStore.load(provider) { [weak self] pasted in
            if case .image(let image) = pasted {
                item.setNoResult()
                DispatchQueue.main.async {
                    self?.onPasteImages?([image])
                }
            } else {
                item.setNoResult()
            }
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard isUserInteractionEnabled else { return false }
        if action == #selector(paste(_:)), isEditable {
            let board = UIPasteboard.general
            if board.hasStrings || board.hasImages || board.contains(pasteboardTypes: [UTType.rtf.identifier]) {
                return true
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        if let onPasteProviders {
            let providers = board.itemProviders
            if !providers.isEmpty {
                onPasteProviders(providers)
                return
            }
        }
        if board.hasStrings, let strings = board.strings, !strings.isEmpty, let onPasteText {
            onPasteText(strings.joined(separator: "\n"))
        } else if board.hasImages, let images = board.images, !images.isEmpty {
            onPasteImages?(images)
        } else {
            super.paste(sender)
        }
    }
}

// MARK: - Unified Page Editor Controller & Single `UndoManager`

@MainActor
final class PageEditorController: ObservableObject {
    let noteId: String
    let undoManager = UndoManager()
    let responderUndoManager = ResponderForwardingUndoManager()

    @Published var drawing: PKDrawing
    @Published private(set) var typedText: String
    private(set) var textBlocks: [PageTextBlock] = []
    private(set) var activeID: UUID?
    var activeBlock: PageTextBlock? { textBlocks.first { $0.id == activeID } }
    var activeText: String { activeBlock?.text ?? "" }
    // Ephemeral UI state belongs to this page, including when SwiftUI rebuilds PageView.
    fileprivate var restoredSelection: NSRange?
    fileprivate var emptyTextPoint: CGPoint?
    @Published var images: [CanvasImageItem]
    @Published var canvasSize: CGSize
    @Published var selectedImageId: String? {
        didSet { if selectedImageId != oldValue && !suppressDidApply { notifyDidApply() } }
    }
    @Published var mode: PageInputMode = .write {
        didSet { if mode != oldValue && !suppressDidApply { notifyDidApply() } }
    }
    @Published var template: PaperTemplate {
        didSet {
            if template != oldValue && !suppressDidApply {
                localSaveDirty = true
                settledClose = false
                notifyDidApply()
            }
        }
    }
    @Published var isDirtySinceLastSummary: Bool
    @Published var canUndo: Bool = false
    @Published var canRedo: Bool = false

    /// Fires synchronously AFTER state mutations complete (never inside `@Published` `willSet`),
    /// avoiding Swift dynamic exclusivity traps while keeping `PageView` 1:1 in sync.
    fileprivate let didApplyChange = PassthroughSubject<Void, Never>()
    private var suppressDidApply = false

    @Published private(set) var saveFailed = false
    private var writeGeneration: UInt = 0
    fileprivate(set) var localSaveDirty: Bool {
        didSet { writeGeneration &+= 1 }
    }
    fileprivate var visualDirtyForAI: Bool
    fileprivate var settledClose = false
    private var lastSettleResult: String?
    fileprivate weak var boundQuickNotes: QuickNotes?
    private var isApplyingUndoRedo = false

    init(
        noteId: String? = nil,
        typedText: String = "",
        drawing: PKDrawing = PKDrawing(),
        images: [CanvasImageItem]? = nil,
        canvasSize: CGSize? = nil,
        template: PaperTemplate = .ruled,
        inkChanged: Bool = false,
        unsaved: Bool = false,
        quickNotes: QuickNotes? = nil
    ) {
        let resolvedId = noteId ?? UUID().uuidString.lowercased()
        self.noteId = resolvedId
        self.boundQuickNotes = quickNotes
        self.template = template

        undoManager.levelsOfUndo = 64
        undoManager.groupsByEvent = false

        var savedLayout: CanvasPageLayout?
        if let explicitImages = images {
            let cleanTyped = typedText.replacingOccurrences(of: "\u{FFFC}", with: "")
            let computedSize = PageStore.enclosingCanvasSize(
                drawing: drawing,
                images: explicitImages,
                minimumSize: canvasSize ?? CGSize(width: PageStore.unitWidth, height: PageStore.unitHeight),
                margin: 24
            )
            self.drawing = drawing
            self.typedText = cleanTyped
            self.images = explicitImages
            self.canvasSize = computedSize
            self.localSaveDirty = unsaved || inkChanged
            self.visualDirtyForAI = inkChanged
            self.isDirtySinceLastSummary = unsaved || inkChanged
        } else {
            let migrated = PageStore.loadOrMigrateCanvasLayout(
                id: resolvedId,
                drawing: drawing,
                fallbackTyped: typedText
            )
            self.drawing = drawing
            self.typedText = migrated.cleanedTyped
            self.images = migrated.layout.images
            savedLayout = migrated.layout
            self.canvasSize = canvasSize.map {
                PageStore.enclosingCanvasSize(drawing: drawing, images: migrated.layout.images, minimumSize: $0, margin: 24)
            } ?? migrated.layout.canvasSize
            self.localSaveDirty = unsaved || inkChanged || migrated.migratedLegacyRich
            self.visualDirtyForAI = inkChanged
            self.isDirtySinceLastSummary = unsaved || inkChanged

            if migrated.migratedLegacyRich, let qn = quickNotes ?? JOATRuntime.shared.brain?.quickNotes {
                if qn.savedNotes.contains(where: { $0.id == resolvedId }) {
                    qn.savePage(
                        id: resolvedId,
                        typed: migrated.cleanedTyped,
                        inkChanged: false,
                        paperTemplate: template.rawValue,
                        quiet: true
                    )
                }
            }
        }
        if images == nil, PageStore.hasPendingDraft(resolvedId) {
            do {
                let data = try Data(contentsOf: PageStore.pendingURL(resolvedId))
                let draft = try PropertyListDecoder().decode(PageStore.PendingDraft.self, from: data)
                self.drawing = try PKDrawing(data: draft.drawing)
                self.typedText = draft.text
                self.images = draft.layout.images
                savedLayout = draft.layout
                self.canvasSize = draft.layout.canvasSize
                self.template = draft.template
                self.visualDirtyForAI = draft.visualChanged
                self.isDirtySinceLastSummary = true
                self.localSaveDirty = true
            } catch {
                draftUnreadable = true
                saveFailed = true
            }
        }
        responderUndoManager.controller = self
        restoreBlocks(from: savedLayout ?? CanvasPageLayout(canvasSize: self.canvasSize, images: self.images))
    }

    fileprivate func restoreBlocks(from layout: CanvasPageLayout) {
        textBlocks = layout.blocks(for: typedText, drawing: drawing)
        activeID = textBlocks.last?.id
    }

    var currentLayout: CanvasPageLayout {
        var layout = CanvasPageLayout(version: 2, canvasSize: canvasSize, images: images,
                                      textOrigin: textBlocks.first?.origin)
        layout.textBlocks = textBlocks.map(\.placement)
        return layout
    }

    var hasAnyContent: Bool {
        !typedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !drawing.strokes.isEmpty
            || !images.isEmpty
    }

    // MARK: Unified Undo / Redo Registration

    private func registerDiscreteUndo(_ actionName: String, _ handler: @escaping (PageEditorController) -> Void) {
        let wasUndoingOrRedoing = undoManager.isUndoing || undoManager.isRedoing
        if wasUndoingOrRedoing {
            undoManager.registerUndo(withTarget: self, handler: handler)
            undoManager.setActionName(actionName)
        } else {
            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self, handler: handler)
            undoManager.setActionName(actionName)
            undoManager.endUndoGrouping()
        }
        refreshUndoFlags()
        if !wasUndoingOrRedoing {
            NotificationCenter.default.post(name: .NSUndoManagerCheckpoint, object: responderUndoManager)
            NotificationCenter.default.post(name: .NSUndoManagerDidCloseUndoGroup, object: responderUndoManager)
        }
    }

    private func notifyDidApply() {
        guard !suppressDidApply else { return }
        didApplyChange.send()
    }

    private func refreshUndoFlags() {
        let u = undoManager.canUndo
        let r = undoManager.canRedo
        if canUndo != u { canUndo = u }
        if canRedo != r { canRedo = r }
    }

    func undo() {
        guard undoManager.canUndo else { return }
        NotificationCenter.default.post(name: .NSUndoManagerWillUndoChange, object: responderUndoManager)
        undoManager.undo()
        refreshUndoFlags()
        notifyDidApply()
        NotificationCenter.default.post(name: .NSUndoManagerDidUndoChange, object: responderUndoManager)
    }

    func redo() {
        guard undoManager.canRedo else { return }
        NotificationCenter.default.post(name: .NSUndoManagerWillRedoChange, object: responderUndoManager)
        undoManager.redo()
        refreshUndoFlags()
        notifyDidApply()
        NotificationCenter.default.post(name: .NSUndoManagerDidRedoChange, object: responderUndoManager)
    }

    // MARK: Ink & Text Mutations

    func applyDrawing(_ newDrawing: PKDrawing, registerUndo: Bool = true) {
        let oldDrawing = drawing
        guard oldDrawing != newDrawing else { return }
        suppressDidApply = true
        drawing = newDrawing
        expandCanvasIfNeeded()
        markModified(visual: true)

        if registerUndo && !isApplyingUndoRedo {
            registerDiscreteUndo("Ink") { target in
                target.performUndoableDrawingSwap(to: oldDrawing)
            }
        } else {
            refreshUndoFlags()
        }
        suppressDidApply = false
        notifyDidApply()
    }

    private func performUndoableDrawingSwap(to restored: PKDrawing) {
        let current = drawing
        suppressDidApply = true
        isApplyingUndoRedo = true
        drawing = restored
        isApplyingUndoRedo = false
        expandCanvasIfNeeded()
        markModified(visual: true)
        registerDiscreteUndo("Ink") { target in
            target.performUndoableDrawingSwap(to: current)
        }
        suppressDidApply = false
        notifyDidApply()
    }

    private struct TextEdit {
        var blocks: [PageTextBlock]
        var active: UUID?
        var point: CGPoint?
        var selection: NSRange?
    }

    private func snapshot(selection: NSRange?) -> TextEdit {
        TextEdit(blocks: textBlocks, active: activeID, point: emptyTextPoint, selection: selection)
    }

    private func applyText(_ edit: TextEdit, undo previous: TextEdit?) {
        suppressDidApply = true
        textBlocks = edit.blocks
        activeID = edit.active
        emptyTextPoint = edit.point
        restoredSelection = edit.selection
        typedText = textBlocks.map(\.text).joined(separator: "\n")
        markModified(visual: false)
        if let previous {
            registerDiscreteUndo("Typing") { target in
                target.applyText(previous, undo: edit)
            }
        } else {
            refreshUndoFlags()
        }
        suppressDidApply = false
        notifyDidApply()
    }

    fileprivate func activateText(_ id: UUID?, at point: CGPoint? = nil) {
        activeID = id
        emptyTextPoint = point
        restoredSelection = nil
        notifyDidApply()
    }

    func updateTypedText(
        _ rawNewText: String, registerUndo: Bool = true,
        origin: CGPoint? = nil, selectionBefore: NSRange? = nil, selectionAfter: NSRange? = nil
    ) {
        let clean = rawNewText.replacingOccurrences(of: "\u{FFFC}", with: "")
        guard activeText != clean else { return }
        let before = snapshot(selection: selectionBefore)
        var after = before
        if let index = after.blocks.firstIndex(where: { $0.id == activeID }) {
            if clean.isEmpty {
                after.point = after.blocks.remove(at: index).origin
                after.active = nil
            } else {
                after.blocks[index].text = clean
            }
        } else if !clean.isEmpty {
            let anchor = origin ?? emptyTextPoint ?? currentLayout.automaticOrigin(drawing: drawing)
            let block = PageTextBlock(origin: PageTextBlock.bounded(anchor), text: clean)
            after.blocks.append(block)
            after.active = block.id
            after.point = nil
        }
        if let index = after.blocks.firstIndex(where: { $0.id == after.active }) {
            after.blocks[index].flowOrder = (before.blocks.map(\.flowOrder).max() ?? -1) &+ 1
        }
        after.selection = selectionAfter
        applyText(after, undo: registerUndo ? before : nil)
    }

    // External additions target the end of the page without replacing a
    // different block that the user is editing.
    fileprivate func appendToPage(_ addition: String, selection: NSRange) {
        let before = snapshot(selection: selection)
        var after = before
        if let last = after.blocks.indices.last {
            after.blocks[last].text = QuickNotes.appending(addition, to: after.blocks[last].text)
            after.blocks[last].flowOrder = (before.blocks.map(\.flowOrder).max() ?? -1) &+ 1
        } else {
            let block = PageTextBlock(origin: currentLayout.automaticOrigin(drawing: drawing), text: addition)
            after.blocks.append(block)
            if after.point == nil { after.active = block.id }
        }
        applyText(after, undo: before)
    }

    // MARK: Floating Image Mutations

    func insertImages(_ uiImages: [UIImage], visibleCanvasRect: CGRect) {
        guard !uiImages.isEmpty else { return }
        let safeRect: CGRect
        if visibleCanvasRect.width > 0 && visibleCanvasRect.height > 0 {
            safeRect = visibleCanvasRect
        } else {
            safeRect = CGRect(origin: .zero, size: canvasSize)
        }

        let targetBaseWidth = min(320, max(140, safeRect.width * 0.55))
        var nextZ = (images.map(\.zIndex).max() ?? -1) + 1
        var added: [CanvasImageItem] = []

        for (idx, image) in uiImages.enumerated() {
            guard let filename = PageStore.storeImage(image, for: noteId) else { continue }
            let aspect: CGFloat = (image.size.width > 0 && image.size.height > 0)
                ? (image.size.height / image.size.width)
                : 0.75
            let w = max(PageStore.minImageDimension, targetBaseWidth)
            let h = max(PageStore.minImageDimension, (w * aspect).rounded())
            let stagger = CGFloat(idx) * 24
            let centerX = safeRect.midX + stagger
            let centerY = safeRect.midY + stagger
            let rawFrame = CGRect(x: centerX - w * 0.5, y: centerY - h * 0.5, width: w, height: h)
            let clamped = PageStore.clampImageFrame(rawFrame)
            let item = CanvasImageItem(
                id: UUID().uuidString.lowercased(),
                filename: filename,
                frame: clamped,
                zIndex: nextZ,
                rotation: 0
            )
            nextZ += 1
            added.append(item)
        }

        guard !added.isEmpty else { return }
        applyInsertedItems(added)
    }

    private func applyInsertedItems(_ itemsToInsert: [CanvasImageItem]) {
        suppressDidApply = true
        images.append(contentsOf: itemsToInsert)
        selectedImageId = itemsToInsert.last?.id
        expandCanvasIfNeeded()
        markModified(visual: true)
        let ids = Set(itemsToInsert.map(\.id))
        registerDiscreteUndo("Insert Image") { target in
            target.removeItemsForUndo(ids: ids, snapshot: itemsToInsert)
        }
        suppressDidApply = false
        notifyDidApply()
    }

    private func removeItemsForUndo(ids: Set<String>, snapshot: [CanvasImageItem]) {
        suppressDidApply = true
        images.removeAll { ids.contains($0.id) }
        if let sel = selectedImageId, ids.contains(sel) {
            selectedImageId = nil
        }
        markModified(visual: true)
        registerDiscreteUndo("Insert Image") { target in
            target.applyInsertedItems(snapshot)
        }
        suppressDidApply = false
        notifyDidApply()
    }

    /// Live frame update during an in-progress pan/pinch/corner drag before `.ended` commits undo.
    func setPreviewImageFrame(id: String, frame: CGRect) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        let clamped = PageStore.clampImageFrame(frame)
        guard images[idx].frame != clamped else { return }
        suppressDidApply = true
        images[idx].frame = clamped
        expandCanvasIfNeeded()
        suppressDidApply = false
        notifyDidApply()
    }

    func moveImage(id: String, from oldFrame: CGRect, to newFrame: CGRect) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        let clampedOld = PageStore.clampImageFrame(oldFrame)
        let clampedNew = PageStore.clampImageFrame(newFrame)
        suppressDidApply = true
        images[idx].frame = clampedNew
        expandCanvasIfNeeded()
        if clampedOld != clampedNew {
            markModified(visual: true)
            registerDiscreteUndo("Move Image") { target in
                target.moveImage(id: id, from: clampedNew, to: clampedOld)
            }
        }
        suppressDidApply = false
        notifyDidApply()
    }

    func resizeImage(id: String, from oldFrame: CGRect, to newFrame: CGRect) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        let clampedOld = PageStore.clampImageFrame(oldFrame)
        let clampedNew = PageStore.clampImageFrame(newFrame)
        suppressDidApply = true
        images[idx].frame = clampedNew
        expandCanvasIfNeeded()
        if clampedOld != clampedNew {
            markModified(visual: true)
            registerDiscreteUndo("Resize Image") { target in
                target.resizeImage(id: id, from: clampedNew, to: clampedOld)
            }
        }
        suppressDidApply = false
        notifyDidApply()
    }

    func bringImageToFront(id: String) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        let oldZ = images[idx].zIndex
        let maxZ = images.map(\.zIndex).max() ?? 0
        let newZ = maxZ + 1
        guard oldZ != newZ || images.count > 1 else { return }
        setImageZIndex(id: id, from: oldZ, to: newZ)
    }

    private func setImageZIndex(id: String, from oldZ: Int, to newZ: Int) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        suppressDidApply = true
        images[idx].zIndex = newZ
        markModified(visual: true)
        registerDiscreteUndo("Arrange Image") { target in
            target.setImageZIndex(id: id, from: newZ, to: oldZ)
        }
        suppressDidApply = false
        notifyDidApply()
    }

    func duplicateImage(id: String) {
        guard let source = images.first(where: { $0.id == id }) else { return }
        let nextZ = (images.map(\.zIndex).max() ?? 0) + 1
        let shifted = PageStore.clampImageFrame(source.frame.offsetBy(dx: 24, dy: 24))
        let copy = CanvasImageItem(
            id: UUID().uuidString.lowercased(),
            filename: source.filename,
            frame: shifted,
            zIndex: nextZ,
            rotation: source.rotation
        )
        applyInsertedItems([copy])
    }

    func deleteImage(id: String) {
        guard let idx = images.firstIndex(where: { $0.id == id }) else { return }
        suppressDidApply = true
        let removed = images.remove(at: idx)
        if selectedImageId == id {
            selectedImageId = nil
        }
        markModified(visual: true)
        registerDiscreteUndo("Delete Image") { target in
            target.restoreDeletedItem(removed, at: min(idx, target.images.count))
        }
        suppressDidApply = false
        notifyDidApply()
    }

    private func restoreDeletedItem(_ item: CanvasImageItem, at index: Int) {
        suppressDidApply = true
        let insertIndex = min(max(0, index), images.count)
        images.insert(item, at: insertIndex)
        selectedImageId = item.id
        expandCanvasIfNeeded()
        markModified(visual: true)
        registerDiscreteUndo("Delete Image") { target in
            target.deleteImage(id: item.id)
        }
        suppressDidApply = false
        notifyDidApply()
    }

    // MARK: 2D Expansion & Zero-Burn Persistence

    func expandCanvasIfNeeded(typedHeight: CGFloat = 0, typedWidth: CGFloat = 0) {
        let nextSize = PageStore.enclosingCanvasSize(
            drawing: drawing,
            typedHeight: typedHeight,
            images: images,
            minimumSize: CGSize(width: max(canvasSize.width, typedWidth), height: canvasSize.height),
            margin: PageStore.edgeExpansionThreshold
        )
        if nextSize != canvasSize {
            settledClose = false
            canvasSize = nextSize
            localSaveDirty = true
            if !suppressDidApply {
                notifyDidApply()
            }
        }
    }

    fileprivate func markModified(visual: Bool) {
        settledClose = false
        localSaveDirty = true
        isDirtySinceLastSummary = true
        if visual {
            visualDirtyForAI = true
        }
    }

    private(set) var draftUnreadable = false
    private var checkpointGeneration: UInt?

    /// Keep an interrupted edit independent of the saved page and all AI work.
    func keepDraft() {
        guard localSaveDirty, !draftUnreadable, checkpointGeneration != writeGeneration else { return }
        let draft = PageStore.PendingDraft(text: typedText, drawing: drawing.dataRepresentation(),
                                           layout: currentLayout, template: template,
                                           visualChanged: visualDirtyForAI)
        do {
            try FileManager.default.createDirectory(at: PageStore.directory, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(draft).write(to: PageStore.pendingURL(noteId),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            checkpointGeneration = writeGeneration
            if saveFailed { saveFailed = false }
        } catch {
            settledClose = false
            saveFailed = true
        }
    }

    func saveLocalToDisk(quickNotes explicitQuickNotes: QuickNotes? = nil, quiet: Bool = false) {
        let qn = explicitQuickNotes ?? boundQuickNotes ?? JOATRuntime.shared.brain?.quickNotes
        guard !draftUnreadable, let qn else {
            saveFailed = true
            settledClose = false
            return
        }
        let shouldWriteCanvas = !textBlocks.isEmpty || !images.isEmpty
            || canvasSize != CGSize(width: PageStore.unitWidth, height: PageStore.unitHeight)
            || FileManager.default.fileExists(atPath: PageStore.canvasURL(noteId).path)
        let layout = shouldWriteCanvas ? currentLayout : nil
        // Backgrounding and teardown must still flush until both file writes complete.
        localSaveDirty = true
        let generation = writeGeneration
        let finish: @MainActor @Sendable (Bool) -> Void = { [self] filesSaved in
            guard generation == writeGeneration else { return }
            if filesSaved {
                qn.savePage(id: noteId, typed: typedText, inkChanged: visualDirtyForAI,
                            paperTemplate: template.rawValue, quiet: quiet,
                            artworkCleared: drawing.strokes.isEmpty && images.isEmpty)
            }
            guard generation == writeGeneration else { return }
            var failed = !filesSaved || qn.saveFailed
            if !failed && PageStore.hasPendingDraft(noteId) {
                do { try FileManager.default.removeItem(at: PageStore.pendingURL(noteId)) }
                catch { failed = true }
            }
            localSaveDirty = failed
            if failed { settledClose = false }
            if saveFailed != failed { saveFailed = failed }
        }
        if quiet {
            PageStore.saveAsync(drawing, noteId, layout: layout, completion: finish)
        } else {
            let inkSaved = PageStore.save(drawing, noteId)
            finish(inkSaved && (layout.map { PageStore.saveCanvasLayout($0, noteId) } ?? true))
        }
    }

    /// Explicit `Save` action (and post-close settle when `AI Summary` is enabled):
    /// flushes `.drawing`, `.canvas.json`, and `quicknotes.json` immediately; runs
    /// 2D composite Vision OCR + summary ONLY when `JOATSettings.shared.notes.autoSummarizeOnSave`
    /// is `true` (making `0` LLM calls when OFF while keeping `needsOCR = true` persisted!).
    func saveAndSummarizeIfEnabled(quickNotes explicitQuickNotes: QuickNotes? = nil) {
        let qn = explicitQuickNotes ?? boundQuickNotes ?? JOATRuntime.shared.brain?.quickNotes
        saveLocalToDisk(quickNotes: qn, quiet: false)
        guard let qn, !saveFailed else { return }

        guard JOATSettings.shared.notes.autoSummarizeOnSave else {
            qn.onStoreChange?()
            qn.publishPanel?()
            return
        }

        let storedNote = qn.savedNotes.first(where: { $0.id == noteId })
        let hasVisualContent = !drawing.strokes.isEmpty || !images.isEmpty
        let shouldRunOCR = visualDirtyForAI
            || storedNote?.needsOCR == true
            || (hasVisualContent && storedNote?.handwriting == nil)
        let shouldRunSummary = isDirtySinceLastSummary
            || storedNote?.summary == nil
            || storedNote?.summaryStale == true

        if shouldRunOCR {
            visualDirtyForAI = false
            isDirtySinceLastSummary = false
            if hasVisualContent {
                Notebook.read(noteId, drawing, quickNotes: qn, automatic: true, offerReminders: false)
            } else {
                qn.pageRead(noteId, handwriting: "NONE", summarize: true, offerReminders: false)
            }
        } else if shouldRunSummary {
            isDirtySinceLastSummary = false
            qn.pageReady(noteId, offerReminders: false)
        }
        qn.onStoreChange?()
        qn.publishPanel?()
    }

    /// Idempotent post-close settle shared by `PageView.closeAndSettle` and `PageEditorView`
    /// fallback teardown (e.g. when Split-View `.id(noteId)` switches pages and
    /// `PageCanvas.dismantleUIView` has already cleared weak `handle.view`).
    @discardableResult
    func settleClose(
        shouldCleanupEmpty: Bool,
        userRenamedTitle: Bool,
        quickNotes explicitQuickNotes: QuickNotes? = nil
    ) -> String? {
        let qn = explicitQuickNotes ?? boundQuickNotes ?? JOATRuntime.shared.brain?.quickNotes
        guard !settledClose else { return lastSettleResult }
        settledClose = true

        guard !draftUnreadable else { settledClose = false; return nil }
        if !hasAnyContent && shouldCleanupEmpty && !userRenamedTitle && !PageStore.hasPendingDraft(noteId) {
            localSaveDirty = false
            visualDirtyForAI = false
            isDirtySinceLastSummary = false
            qn?.deleteEmptyPageIfUntouched(noteId)
            lastSettleResult = nil
            return nil
        }

        if JOATSettings.shared.notes.autoSavePages {
            if localSaveDirty || isDirtySinceLastSummary {
                saveAndSummarizeIfEnabled(quickNotes: qn)
            }
        } else {
            keepDraft()
        }
        lastSettleResult = noteId
        return noteId
    }
}

// MARK: - Saving, Draft Migration & Quota-Safe 2D Composite Vision OCR (`Notebook`)

@MainActor
enum Notebook {
    static let readingChangedNotification = Notification.Name("joat.notebook.readingChanged")
    static let autoSaveDebounceSeconds: TimeInterval = 2.0

    /// Pages whose handwriting/images are currently being read by `OnPhoneAI`.
    static private(set) var reading: Set<String> = []

    /// Safe compatible entry point: migrates any legacy `draft.json` (+ `draft-*.jpg`)
    /// into `<resolvedId>.canvas.json` + `<resolvedId>.drawing` + clean `typed`, then clears draft.
    static func recoverDraft(quickNotes: QuickNotes, except: String?? = .none) {
        guard let d = PageStore.readDraft() else { return }
        if let except, d.draft.noteId == except { return }

        let fm = FileManager.default
        let rawText = d.segmentText ?? d.draft.typed
        let cleanTyped = rawText.replacingOccurrences(of: "\u{FFFC}", with: "")
        let hasInk = !d.drawing.strokes.isEmpty
        let hasImages = !d.imageFiles.isEmpty
        if d.draft.noteId == nil && cleanTyped.isEmpty && !hasInk && !hasImages {
            PageStore.clearDraft()
            return
        }
        // Recover separately if there is already a saved version. Persist the new
        // identity first so a failed copy can be retried without duplicating it.
        var draft = d.draft
        if let id = draft.noteId {
            guard !id.isEmpty, id != ".", id != "..", id != PageStore.draftId, !id.contains("/"),
                  !quickNotes.isEditingPage(id),
                  !quickNotes.trashedVoiceNotes.contains(where: { $0.id == id }) else { return }
            if quickNotes.savedNotes.contains(where: { $0.id == id }) || PageStore.hasPendingDraft(id) {
                draft.noteId = nil
            }
        }
        if draft.noteId == nil {
            draft.noteId = UUID().uuidString.lowercased()
            do {
                try JSONEncoder().encode(draft).write(to: PageStore.draftURL,
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { return }
        }
        guard let resolvedId = draft.noteId else { return }

        var items: [CanvasImageItem] = []
        var cumulativeHeight: CGFloat = 0
        let prefix = "\(PageStore.draftId)-"
        for (idx, oldName) in d.imageFiles.enumerated() {
            let suffix = oldName.hasPrefix(prefix) ? String(oldName.dropFirst(prefix.count)) : oldName
            let newName = "\(resolvedId)-\(suffix)"
            let srcURL = PageStore.directory.appendingPathComponent(oldName)
            let dstURL = PageStore.directory.appendingPathComponent(newName)
            guard oldName.hasPrefix(prefix), oldName.hasSuffix(".jpg"), !oldName.contains("/"),
                  let bytes = try? Data(contentsOf: srcURL), let loaded = UIImage(data: bytes) else { return }
            if fm.fileExists(atPath: dstURL.path) {
                guard (try? Data(contentsOf: dstURL)) == bytes else { return }
            } else {
                do {
                    try bytes.write(to: dstURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch { return }
            }
            let size = PageStore.migratedImageSize(for: loaded)
            let frame = PageStore.clampImageFrame(
                CGRect(x: 24, y: 24 + cumulativeHeight, width: size.width, height: size.height)
            )
            items.append(CanvasImageItem(
                id: UUID().uuidString.lowercased(),
                filename: newName,
                frame: frame,
                zIndex: idx,
                rotation: 0
            ))
            cumulativeHeight += frame.height + 16
        }

        if hasInk || fm.fileExists(atPath: PageStore.url(PageStore.draftId).path) {
            guard PageStore.save(d.drawing, resolvedId) else { return }
        }
        let canvasSize = PageStore.enclosingCanvasSize(
            drawing: d.drawing,
            images: items,
            minimumSize: CGSize(width: PageStore.unitWidth, height: PageStore.unitHeight),
            margin: 24
        )
        guard PageStore.saveCanvasLayout(
            CanvasPageLayout(version: 1, canvasSize: canvasSize, images: items), resolvedId
        ) else { return }
        quickNotes.savePage(id: resolvedId, typed: cleanTyped, inkChanged: draft.inkChanged || hasImages || hasInk)
        guard !quickNotes.saveFailed else { return }
        PageStore.clearDraft()
        Log.add("notebook: migrated legacy page draft -> \(resolvedId.prefix(6)).canvas.json (\(items.count) image\(items.count == 1 ? "" : "s"))")
    }

    static func recoverIfClosed(quickNotes: QuickNotes) {
        if PageView.open == nil { recoverDraft(quickNotes: quickNotes) }
    }

    /// Newer ink that arrived while the page was being read: read once more after.
    static private var rereadPending: [String: (drawing: PKDrawing, automatic: Bool, offerReminders: Bool, revision: Int)] = [:]
    /// Why the last reading of a page failed (shown on the page's insight card).
    static private(set) var readProblems: [String: String] = [:]

    /// Routes 2D composite vision OCR (`PageStore.compositeOCRTiles`) through
    /// OnPhoneAI. An explicit read requests transcription only.
    /// Reminder extraction is strictly opt-in (`offerReminders: Bool = false` default).
    static func read(
        _ id: String,
        _ drawing: PKDrawing,
        quickNotes: QuickNotes,
        automatic: Bool = false,
        offerReminders: Bool = false,
        completion: ((Result<String, MacLink.Failure>) -> Void)? = nil
    ) {
        guard !automatic || JOATSettings.shared.notes.autoSummarizeOnSave else {
            completion?(.failure(.empty))
            return
        }
        let fallbackTyped = quickNotes.savedNotes.first(where: { $0.id == id })?.typed ?? ""
        let (layout, _, _) = PageStore.loadOrMigrateCanvasLayout(
            id: id,
            drawing: drawing,
            fallbackTyped: fallbackTyped
        )
        let hasStrokes = !drawing.strokes.isEmpty
        let hasImages = !layout.images.isEmpty
        let revision = quickNotes.artworkRevision[id, default: 0]
        guard hasStrokes || hasImages else {
            rereadPending[id] = nil
            quickNotes.pageRead(id, handwriting: "NONE", summarize: automatic, offerReminders: offerReminders)
            completion?(.failure(.empty))
            return
        }
        guard !reading.contains(id) else {
            let earlier = rereadPending[id]?.offerReminders ?? false
            rereadPending[id] = (drawing, automatic, offerReminders || earlier, revision)
            Log.add("notebook: page \(id.prefix(6)) changed while being read; reading again after")
            completion?(.failure(.empty))
            return
        }
        guard OnPhoneAI.shared.visionConfigured else {
            Log.add("notebook: handwriting not read: no Gemini or Claude key on this phone")
            readProblems[id] = "Handwriting is not read: no Claude or Gemini key on this phone."
            if automatic { quickNotes.pageReady(id, offerReminders: offerReminders) }
            NotificationCenter.default.post(name: readingChangedNotification, object: id)
            completion?(.failure(.notConfigured))
            return
        }
        reading.insert(id)
        readProblems[id] = nil
        NotificationCenter.default.post(name: readingChangedNotification, object: id)
        let hold = BackgroundHold("JOAT read page")
        let pagesDir = PageStore.directory

        Task.detached(priority: .userInitiated) {
            let tiles = PageStore.compositeOCRTiles(
                drawing: drawing,
                layout: layout,
                pagesDirectory: pagesDir
            )
            await MainActor.run {
                guard !tiles.isEmpty, !automatic || JOATSettings.shared.notes.autoSummarizeOnSave,
                      quickNotes.savedNotes.contains(where: { $0.id == id }), quickNotes.artworkRevision[id, default: 0] == revision else {
                    reading.remove(id)
                    if let again = rereadPending.removeValue(forKey: id),
                       again.revision == quickNotes.artworkRevision[id, default: 0] {
                        read(id, again.drawing, quickNotes: quickNotes, automatic: again.automatic, offerReminders: again.offerReminders)
                    }
                    NotificationCenter.default.post(name: readingChangedNotification, object: id)
                    completion?(.failure(.empty))
                    hold.end(after: quickNotes.isSummarizing(id) ? 20 : 0)
                    return
                }
                Log.add("notebook: reading 2D page \(id.prefix(6)), \(tiles.count) composite tile\(tiles.count == 1 ? "" : "s")")
                OnPhoneAI.shared.readHandwriting(tiles, pasted: []) { result in
                    Task { @MainActor in
                        reading.remove(id)
                        let again = rereadPending.removeValue(forKey: id)
                        guard quickNotes.savedNotes.contains(where: { $0.id == id }) else {
                            NotificationCenter.default.post(name: readingChangedNotification, object: id)
                            completion?(.failure(.empty))
                            hold.end(after: 0)
                            return
                        }
                        let current = quickNotes.artworkRevision[id, default: 0]
                        var accepted: Result<String, MacLink.Failure> = current == revision && again == nil ? result : .failure(.empty)
                        switch accepted {
                        case .success(let text):
                            quickNotes.pageRead(
                                id,
                                handwriting: text,
                                summarize: automatic && JOATSettings.shared.notes.autoSummarizeOnSave,
                                offerReminders: offerReminders
                            )
                            if quickNotes.saveFailed {
                                readProblems[id] = "Couldn’t save the transcription. Check storage and try again."
                                accepted = .failure(.empty)
                            }
                        case .failure where current != revision || again != nil: break
                        case .failure(let f):
                            Log.add("notebook: handwriting not read: \(MacLink.explain(f))")
                            readProblems[id] = "Handwriting not read: \(MacLink.explain(f))"
                            if automatic && JOATSettings.shared.notes.autoSummarizeOnSave && again == nil {
                                quickNotes.pageReady(id, offerReminders: offerReminders)
                            }
                        }
                        NotificationCenter.default.post(name: readingChangedNotification, object: id)
                        completion?(accepted)
                        if let again, again.revision == current {
                            read(
                                id,
                                again.drawing,
                                quickNotes: quickNotes,
                                automatic: again.automatic,
                                offerReminders: again.offerReminders || offerReminders
                            )
                        }
                        hold.end(after: quickNotes.isSummarizing(id) ? 20 : 0)
                    }
                }
            }
        }
    }
}

/// Keeps JOAT Brain running briefly in the background so an explicit save read/summary finishes cleanly.
@MainActor
final class BackgroundHold {
    private var task: UIBackgroundTaskIdentifier = .invalid

    init(_ name: String) {
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end(after: 0) }
        }
    }

    func end(after seconds: TimeInterval) {
        guard task != .invalid else { return }
        if seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in end(after: 0) }
            return
        }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

// MARK: - Floating Image Subview (`FloatingImageOverlayView`)

final class FloatingImageOverlayView: UIView {
    enum Corner: CaseIterable {
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
    }

    enum MiniBarAction: CaseIterable {
        case bringFront
        case duplicate
        case delete

        var title: String {
            switch self {
            case .bringFront: return "Front"
            case .duplicate: return "Duplicate"
            case .delete: return "Delete"
            }
        }

        var iconName: String {
            switch self {
            case .bringFront: return "square.2.layers.3d.top.filled"
            case .duplicate: return "plus.square.on.square"
            case .delete: return "trash"
            }
        }
    }

    static let cornerHandleHitDimension: CGFloat = 44
    private static let cornerVisualDiameter: CGFloat = 13
    private static let emeraldUIColor = UIColor(red: 0.16, green: 0.68, blue: 0.48, alpha: 1.0)

    let itemId: String
    private(set) var filename: String = ""
    private let imageView = UIImageView()
    private let selectionBorder = CAShapeLayer()
    private var handleCircles: [Corner: UIView] = [:]
    private let miniBar = UIStackView()
    private var miniBarButtons: [MiniBarAction: UIButton] = [:]

    var onMiniBarAction: ((MiniBarAction) -> Void)?

    var isSelectedImage: Bool = false {
        didSet {
            guard isSelectedImage != oldValue else { return }
            updateSelectionChrome()
        }
    }

    init(item: CanvasImageItem, image: UIImage?) {
        self.itemId = item.id
        self.filename = item.filename
        super.init(frame: item.frame)
        clipsToBounds = false
        backgroundColor = .clear

        imageView.image = image
        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 4
        addSubview(imageView)

        selectionBorder.fillColor = nil
        selectionBorder.strokeColor = Self.emeraldUIColor.cgColor
        selectionBorder.lineWidth = 2.0
        selectionBorder.isHidden = true
        layer.addSublayer(selectionBorder)

        for corner in Corner.allCases {
            let dot = UIView(frame: CGRect(x: 0, y: 0, width: Self.cornerVisualDiameter, height: Self.cornerVisualDiameter))
            dot.backgroundColor = .white
            dot.layer.cornerRadius = Self.cornerVisualDiameter * 0.5
            dot.layer.borderWidth = 2.2
            dot.layer.borderColor = Self.emeraldUIColor.cgColor
            dot.layer.shadowColor = UIColor.black.cgColor
            dot.layer.shadowOpacity = 0.18
            dot.layer.shadowRadius = 2
            dot.layer.shadowOffset = CGSize(width: 0, height: 1)
            dot.isHidden = true
            dot.isUserInteractionEnabled = false
            addSubview(dot)
            handleCircles[corner] = dot
        }

        miniBar.axis = .horizontal
        miniBar.spacing = 4
        miniBar.alignment = .center
        miniBar.distribution = .equalSpacing
        miniBar.backgroundColor = UIColor(white: 0.12, alpha: 0.92)
        miniBar.layer.cornerRadius = 14
        miniBar.isLayoutMarginsRelativeArrangement = true
        miniBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        miniBar.isHidden = true

        for action in MiniBarAction.allCases {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: action.iconName)
            config.title = action.title
            config.imagePadding = 4
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .small)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
                return out
            }
            config.baseForegroundColor = action == .delete ? .systemRed : .white
            config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)
            let btn = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.onMiniBarAction?(action)
            })
            miniBar.addArrangedSubview(btn)
            miniBarButtons[action] = btn
        }
        addSubview(miniBar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(item: CanvasImageItem, image: UIImage?, selected: Bool) {
        if filename != item.filename || imageView.image == nil {
            filename = item.filename
            imageView.image = image
        }
        if frame != item.frame {
            frame = item.frame
        }
        if abs(item.rotation) > 0.0001 {
            transform = CGAffineTransform(rotationAngle: CGFloat(item.rotation))
        } else if !transform.isIdentity {
            transform = .identity
        }
        isSelectedImage = selected
        setNeedsLayout()
    }

    private func updateSelectionChrome() {
        selectionBorder.isHidden = !isSelectedImage
        for dot in handleCircles.values {
            dot.isHidden = !isSelectedImage
        }
        miniBar.isHidden = !isSelectedImage
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        selectionBorder.frame = bounds
        selectionBorder.path = UIBezierPath(roundedRect: bounds, cornerRadius: 4).cgPath

        for corner in Corner.allCases {
            handleCircles[corner]?.center = cornerCenter(for: corner)
        }

        if isSelectedImage {
            let fitting = miniBar.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            let barW = max(180, fitting.width)
            let barH = max(32, fitting.height)
            let barY: CGFloat = frame.minY >= (barH + 16) ? -(barH + 10) : (bounds.height + 10)
            miniBar.frame = CGRect(
                x: (bounds.width - barW) * 0.5,
                y: barY,
                width: barW,
                height: barH
            )
        }
    }

    func cornerCenter(for corner: Corner) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: 0, y: 0)
        case .topRight: return CGPoint(x: bounds.width, y: 0)
        case .bottomLeft: return CGPoint(x: 0, y: bounds.height)
        case .bottomRight: return CGPoint(x: bounds.width, y: bounds.height)
        }
    }

    /// Guaranteed `>= 44 × 44 pt` hit target centered on `corner` (expanding in canvas coordinates
    /// when `zoomScale < 1` so screen-space hit area is always `>= 44 × 44 pt`).
    func cornerHandleHitRect(for corner: Corner, zoomScale: CGFloat = 1.0) -> CGRect {
        let effectiveZoom = max(0.1, zoomScale)
        let hitSide = max(Self.cornerHandleHitDimension, Self.cornerHandleHitDimension / effectiveZoom)
        let c = cornerCenter(for: corner)
        return CGRect(x: c.x - hitSide * 0.5, y: c.y - hitSide * 0.5, width: hitSide, height: hitSide)
    }

    func hitCorner(at localPoint: CGPoint, zoomScale: CGFloat) -> Corner? {
        guard isSelectedImage else { return nil }
        for corner in Corner.allCases {
            if cornerHandleHitRect(for: corner, zoomScale: zoomScale).contains(localPoint) {
                return corner
            }
        }
        return nil
    }

    func hitMiniBarAction(at localPoint: CGPoint) -> MiniBarAction? {
        guard isSelectedImage, !miniBar.isHidden else { return nil }
        let barPoint = convert(localPoint, to: miniBar)
        guard miniBar.bounds.insetBy(dx: -6, dy: -6).contains(barPoint) else { return nil }
        for (action, button) in miniBarButtons {
            let btnPoint = miniBar.convert(barPoint, to: button)
            if button.bounds.insetBy(dx: -4, dy: -6).contains(btnPoint) {
                return action
            }
        }
        return nil
    }

    /// Apple Pencil touches in `.write` mode pass straight through `FloatingImageOverlayView` to `PKCanvasView`.
    func shouldPassThroughTouch(touchType: UITouch.TouchType, mode: PageInputMode) -> Bool {
        mode == .write && touchType == .pencil
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if bounds.contains(point) { return true }
        if isSelectedImage {
            for corner in Corner.allCases where cornerHandleHitRect(for: corner).contains(point) {
                return true
            }
            if !miniBar.isHidden && miniBar.frame.insetBy(dx: -6, dy: -6).contains(point) {
                return true
            }
        }
        return false
    }
}

// MARK: - The 2D Freeform Page Canvas (`PageView`)

final class PageView: UIView, UITextViewDelegate, PKCanvasViewDelegate, PKToolPickerObserver, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    static let sheet = CGSize(width: PageStore.unitWidth, height: PageStore.unitHeight)
    static weak var open: PageView?
    private static let pages = NSHashTable<PageView>.weakObjects()
    private static let pickers = NSHashTable<PKToolPicker>.weakObjects()
    static let launched: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let t = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }()

    let controller: PageEditorController
    let scrollView = UIScrollView()
    let contentContainer = UIView()
    let sheetLines = SheetLines()
    // Use TextKit 1 for matching exclusion and line-fragment geometry in the
    // editable view and the noninteractive text behind it.
    let textView = PastingTextView(usingTextLayoutManager: false)
    private let textBackground = PageTextBackground()
    private var representedID: UUID?
    private var appliedExclusions: [CGRect] = []
    private var sceneDrawing: PKDrawing?
    private var sceneImages: [CanvasImageItem] = []
    private var sceneFont: UIFont?
    private let imagesContainer = UIView()
    private let readOnlyInk = UIImageView()
    private var inkPresentation: Task<Void, Never>?
    let canvas: PKCanvasView = UnifiedInkCanvasView()
    private let toolPicker = PKToolPicker()

    /// Concrete per-page identifier used for immediate continuous persistence.
    var pageId: String { controller.noteId }
    var noteId: String? { controller.noteId }

    private var fitScale: CGFloat = 0
    var fitWidthScale: CGFloat { fitScale }

    private var saveTimer: Timer?
    private weak var quickNotesOverride: QuickNotes?
    private var didAcquireEditingLock = false
    private var syncingFromController = false
    private var settingDrawing = false
    private var lastViewportBoundsSize: CGSize = .zero
    private var toolInsetBottom: CGFloat = 0
    private var appliedMode: PageInputMode?
    private var pendingTap: CGPoint? {
        get { controller.emptyTextPoint }
        set { controller.emptyTextPoint = newValue }
    }
    private var paperTouchPoint: CGPoint?
    private var selectionAtTouchDown: NSRange?
    private var selectionBeforeTyping: NSRange?
    private var acceptsPaste = true
    private var pasteRequest: UUID?
    var onImportError: ((String) -> Void)?
    private lazy var paperTap = UITapGestureRecognizer(target: self, action: #selector(handlePaperTap(_:)))
    private lazy var paperPress = UILongPressGestureRecognizer(target: self, action: #selector(handlePaperPress(_:)))
    private let paperMenu = UIEditMenuInteraction(delegate: nil)
    private var lastInk: PKToolPickerItem?
    private var cancellables: Set<AnyCancellable> = []
    private var imageViewMap: [String: FloatingImageOverlayView] = [:]
    private var cachedDiskImages: [String: UIImage] = [:]

    /// Active `FloatingImageOverlayView` subviews sorted by `zIndex`.
    var floatingImageViews: [FloatingImageOverlayView] {
        imagesContainer.subviews.compactMap { $0 as? FloatingImageOverlayView }
    }

    // Gesture state for 2D floating image manipulation
    private lazy var imageTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleImageTap(_:)))
    private lazy var imagePanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleImagePan(_:)))
    private lazy var imagePinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handleImagePinch(_:)))

    private enum ManipulationKind {
        case move(id: String, initialFrame: CGRect)
        case resizeCorner(id: String, corner: FloatingImageOverlayView.Corner, initialFrame: CGRect, aspect: CGFloat)
    }
    private var activeManipulation: ManipulationKind?
    private var pinchInitialFrame: (id: String, frame: CGRect)?

    var shouldCleanupEmptyOnClose = false
    var userRenamedTitle = false
    var onUndoStateChange: ((_ canUndo: Bool, _ canRedo: Bool) -> Void)?
    var onZoomOutPencilOnlyChange: ((Bool) -> Void)?

    override var undoManager: UndoManager? { controller.responderUndoManager }

    var template: PaperTemplate {
        get { controller.template }
        set {
            guard controller.template != newValue else { return }
            controller.template = newValue
            sheetLines.template = newValue
        }
    }

    var writing: Bool {
        get { controller.mode == .write }
        set {
            let nextMode: PageInputMode = newValue ? .write : .type
            if controller.mode != nextMode {
                controller.mode = nextMode
            }
            applyMode()
        }
    }

    var canUndo: Bool { controller.canUndo }
    var canRedo: Bool { controller.canRedo }
    var typedText: String { controller.typedText }
    var currentDrawing: PKDrawing { controller.drawing }
    var hasAnyContent: Bool { controller.hasAnyContent }
    var rich: NSAttributedString {
        NSAttributedString(string: controller.typedText, attributes: PageStore.textAttributes)
    }

    /// Designated 2D initializer binding `PageView` to a retained `PageEditorController`.
    init(controller: PageEditorController, quickNotes: QuickNotes? = nil) {
        self.controller = controller
        self.quickNotesOverride = quickNotes
        super.init(frame: .zero)
        Self.open = self
        controller.boundQuickNotes = quickNotes ?? controller.boundQuickNotes
        acquireEditingLockIfNeeded()

        overrideUserInterfaceStyle = .light
        toolPicker.colorUserInterfaceStyle = .light
        backgroundColor = UIColor(red: 0.92, green: 0.91, blue: 0.89, alpha: 1.0)

        // Outer 2D UIScrollView: free horizontal & vertical pan/zoom, zero directional lock
        scrollView.isDirectionalLockEnabled = false
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = true
        scrollView.bouncesZoom = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        addSubview(scrollView)

        contentContainer.backgroundColor = .clear
        contentContainer.clipsToBounds = false
        scrollView.addSubview(contentContainer)

        sheetLines.template = controller.template
        contentContainer.addSubview(sheetLines)

        textBackground.backgroundColor = .clear
        textBackground.isOpaque = false
        textBackground.isUserInteractionEnabled = false
        textBackground.isHidden = true
        contentContainer.addSubview(textBackground)
        textView.forwardingUndoManager = controller.responderUndoManager
        textView.font = PageStore.pageFont
        textView.adjustsFontForContentSizeCategory = true
        representedID = controller.activeID
        textView.text = controller.activeText
        if let selection = controller.restoredSelection, Range(selection, in: controller.activeText) != nil {
            textView.selectedRange = selection
        } else {
            textView.selectedRange = NSRange(location: controller.activeText.utf16.count, length: 0)
        }
        textView.typingAttributes = PageStore.textAttributes
        textView.acceptsTextTouch = { [weak self] local in
            guard let self else { return false }
            let point = self.textView.convert(local, to: self.contentContainer)
            if let hit = self.textBackground.scene?.hit(at: point) {
                return hit.block.id == self.controller.activeID
            }
            if let range = self.textView.selectedTextRange, !range.isEmpty {
                return [range.start, range.end].contains {
                    self.textView.caretRect(for: $0).insetBy(dx: -18, dy: -18).contains(local)
                }
            }
            return false
        }
        textView.onPasteProviders = { [weak self] providers in
            self?.pasteItems(providers, onFailure: self?.onImportError)
        }
        textView.onPasteImages = { [weak self] imgs in
            self?.insert(images: imgs)
        }
        textView.acceptImages()
        textView.isScrollEnabled = false
        textView.contentInsetAdjustmentBehavior = .never
        textView.scrollsToTop = false
        textView.backgroundColor = .clear
        textView.onPasteText = { [weak self] in self?.insert(images: [], text: $0) }
        textView.textContainer.lineFragmentPadding = 0
        // A hold on blank paper or inactive text must activate the correct
        // block before asking the responder for the edit menu.
        textView.addInteraction(paperMenu)
        paperPress.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        paperPress.minimumPressDuration = 0.35
        paperPress.delegate = self
        contentContainer.addGestureRecognizer(paperPress)
        paperTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        paperTap.cancelsTouchesInView = false
        paperTap.delegate = self
        contentContainer.addGestureRecognizer(paperTap)
        textView.delegate = self
        contentContainer.addSubview(textView)

        // The parent handles image gestures. A full-size interactive layer swallows text taps.
        imagesContainer.isUserInteractionEnabled = false
        imagesContainer.backgroundColor = .clear
        imagesContainer.clipsToBounds = false
        contentContainer.addSubview(imagesContainer)

        (canvas as? UnifiedInkCanvasView)?.forwardingUndoManager = controller.responderUndoManager
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        // `.default` follows iOS's "Only Draw with Apple Pencil" setting while the tool picker shows.
        // `.anyInput` ignores it.
        canvas.drawingPolicy = .default
        canvas.delegate = self
        settingDrawing = true
        canvas.drawing = controller.drawing
        settingDrawing = false
        contentContainer.addSubview(canvas)
        readOnlyInk.isUserInteractionEnabled = false
        contentContainer.addSubview(readOnlyInk)

        // Finger-only floating image gestures on `contentContainer` so Apple Pencil strokes in
        // `.write` mode pass straight through to `PKCanvasView` with 0 ms delay!
        imageTapGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        imageTapGesture.cancelsTouchesInView = true
        imageTapGesture.delegate = self
        contentContainer.addGestureRecognizer(imageTapGesture)

        imagePanGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        imagePanGesture.maximumNumberOfTouches = 1
        imagePanGesture.delegate = self
        contentContainer.addGestureRecognizer(imagePanGesture)

        imagePinchGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        imagePinchGesture.delegate = self
        contentContainer.addGestureRecognizer(imagePinchGesture)

        canvas.drawingGestureRecognizer.require(toFail: imagePanGesture)
        scrollView.panGestureRecognizer.require(toFail: imagePanGesture)

        toolPicker.addObserver(canvas)
        toolPicker.addObserver(self)
        if !(toolPicker.selectedToolItem is PKToolPickerInkingItem),
           let pen = toolPicker.toolItems.first(where: { $0 is PKToolPickerInkingItem }) {
            toolPicker.selectedToolItem = pen
        }
        if toolPicker.selectedToolItem is PKToolPickerInkingItem {
            lastInk = toolPicker.selectedToolItem
        }

        Self.pages.add(self)
        Self.pickers.add(toolPicker)
        let up = Int(Date().timeIntervalSince(Self.launched))
        Log.add("notebook: 2D page \(controller.noteId.prefix(6)) opened (\(controller.template.rawValue)); "
            + "\(Self.pages.allObjects.count) page views alive; up \(up / 3600) h \(up / 60 % 60) min")

        for name in [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIScene.didDisconnectNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleAppBackgrounding),
                name: name,
                object: nil
            )
        }

        bindController()
        applyMode()
        syncFloatingImageViews(images: controller.images, selectedId: controller.selectedImageId)
        applyCanvasGeometry(size: controller.canvasSize, forceInitialFit: false)
    }

    /// Backwards-compatible convenience initializer preserved for existing callers and
    /// `tests/ios/test_phone_brain_surfaces_and_prompts.swift`.
    convenience init(
        noteId: String?,
        typed: String,
        rich: NSAttributedString?,
        drawing: PKDrawing,
        template: PaperTemplate = .ruled,
        inkChanged: Bool = false,
        unsaved: Bool = false,
        quickNotes: QuickNotes? = nil
    ) {
        let resolvedId = noteId ?? UUID().uuidString.lowercased()
        let baseTyped: String
        if let rich, !rich.string.isEmpty {
            baseTyped = rich.string.replacingOccurrences(of: "\u{FFFC}", with: "")
        } else {
            baseTyped = typed.replacingOccurrences(of: "\u{FFFC}", with: "")
        }

        var migrated = PageStore.loadOrMigrateCanvasLayout(
            id: resolvedId,
            drawing: drawing,
            fallbackTyped: baseTyped
        )

        // If an in-memory legacy NSAttributedString carried NSTextAttachments without a `.page.json`, extract them too.
        if let rich, migrated.layout.images.isEmpty {
            var extracted: [UIImage] = []
            rich.enumerateAttribute(.attachment, in: NSRange(location: 0, length: rich.length)) { value, _, _ in
                if let att = value as? NSTextAttachment, let img = att.image {
                    extracted.append(img)
                }
            }
            if !extracted.isEmpty {
                var items: [CanvasImageItem] = []
                var cumulativeY: CGFloat = 0
                for (idx, img) in extracted.enumerated() {
                    if let fname = PageStore.storeImage(img, for: resolvedId) {
                        let sz = PageStore.migratedImageSize(for: img)
                        let fr = PageStore.clampImageFrame(CGRect(x: 24, y: 24 + cumulativeY, width: sz.width, height: sz.height))
                        items.append(CanvasImageItem(filename: fname, frame: fr, zIndex: idx))
                        cumulativeY += fr.height + 16
                    }
                }
                migrated.layout.images = items
                migrated.layout.canvasSize = PageStore.enclosingCanvasSize(
                    drawing: drawing,
                    images: items,
                    minimumSize: migrated.layout.canvasSize,
                    margin: 24
                )
            }
        }

        let ctrl = PageEditorController(
            noteId: resolvedId,
            typedText: migrated.cleanedTyped,
            drawing: drawing,
            images: migrated.layout.images,
            canvasSize: migrated.layout.canvasSize,
            template: template,
            inkChanged: inkChanged || migrated.migratedLegacyRich,
            unsaved: unsaved || migrated.migratedLegacyRich,
            quickNotes: quickNotes
        )
        ctrl.restoreBlocks(from: migrated.layout)
        self.init(controller: ctrl, quickNotes: quickNotes)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func acquireEditingLockIfNeeded() {
        guard !didAcquireEditingLock else { return }
        if let qn = quickNotesOverride ?? JOATRuntime.shared.brain?.quickNotes {
            qn.beginEditingPage(controller.noteId)
            qn.editorAppend[controller.noteId] = { [weak self, weak qn] addition in
                guard Thread.isMainThread else { return false }
                return MainActor.assumeIsolated {
                    guard let self, let qn, self.didAcquireEditingLock, !self.controller.settledClose,
                          !self.controller.draftUnreadable,
                          JOATSettings.shared.notes.autoSavePages || !self.controller.localSaveDirty,
                          self.textView.markedTextRange == nil else { return false }
                    let selection = self.textView.selectedRange
                    self.controller.appendToPage(addition, selection: selection)
                    self.controller.saveLocalToDisk(quickNotes: qn)
                    return !self.controller.saveFailed
                }
            }
            didAcquireEditingLock = true
        }
    }

    private func releaseEditingLockIfNeeded() {
        guard didAcquireEditingLock else { return }
        didAcquireEditingLock = false
        (quickNotesOverride ?? JOATRuntime.shared.brain?.quickNotes)?.endEditingPage(controller.noteId)
    }

    private func bindController() {
        controller.didApplyChange
            .sink { [weak self] in
                self?.syncFromController()
            }
            .store(in: &cancellables)
    }

    private func syncFromController() {
        guard !syncingFromController else { return }
        syncingFromController = true
        defer { syncingFromController = false }

        if sheetLines.template != controller.template {
            sheetLines.template = controller.template
        }
        let changedBlock = representedID != controller.activeID
        let textChanged = textView.text != controller.activeText || changedBlock
        if textChanged {
            representedID = controller.activeID
            textView.text = controller.activeText
            textView.typingAttributes = PageStore.textAttributes
            if let range = controller.restoredSelection, Range(range, in: controller.activeText) != nil {
                textView.selectedRange = range
            } else {
                textView.selectedRange = NSRange(location: controller.activeText.utf16.count, length: 0)
            }
        }
        // A mode change is dispatched synchronously by the picker. PencilKit
        // may already have the last stroke while its delegate is still queued.
        if appliedMode == .write && !writing {
            captureInk()
        } else if canvas.drawing != controller.drawing {
            settingDrawing = true
            canvas.drawing = controller.drawing
            settingDrawing = false
            if !writing { refreshInkPresentation() }
        }
        syncFloatingImageViews(images: controller.images, selectedId: controller.selectedImageId)
        applyCanvasGeometry(size: controller.canvasSize, forceInitialFit: false)
        applyMode(controller.mode)
        if !controller.typedText.isEmpty { expandForText() }
        if textChanged && (!changedBlock || controller.restoredSelection != nil) { revealCaret() }
        if controller.localSaveDirty {
            scheduleQuietAutoSave()
        }
        onUndoStateChange?(controller.canUndo, controller.canRedo)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        appliedMode = nil
        if window != nil {
            controller.settledClose = false
            acquireEditingLockIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.applyMode()
                self?.notifyUndoState()
            }
        } else {
            flushAutoSave(triggerOCR: false, quiet: true)
        }
    }

    // MARK: - Undo / Redo Forwarding

    func performUndo() {
        controller.undo()
        notifyUndoState()
    }

    func performRedo() {
        controller.redo()
        notifyUndoState()
    }

    func notifyUndoState() {
        onUndoStateChange?(controller.canUndo, controller.canRedo)
    }

    // MARK: - Zero-Burn Backgrounding, Dismantle & Explicit Settle

    private func scheduleQuietAutoSave() {
        guard controller.localSaveDirty, JOATSettings.shared.notes.autoSavePages else { return }
        controller.settledClose = false
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: Notebook.autoSaveDebounceSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard JOATSettings.shared.notes.autoSavePages else { return }
                _ = self?.flushAutoSave(triggerOCR: false, quiet: true)
            }
        }
    }

    /// Backgrounding or locking the phone flushes locally ONLY — 0 OCR/LLM token burn!
    @objc private func handleAppBackgrounding() {
        finishPageInput()
        _ = flushAutoSave(triggerOCR: false, offerReminders: false, quiet: false)
    }

    /// Called by `PageCanvas.dismantleUIView` on rotation or view teardown — 0 OCR/LLM calls!
    func flushLocalOnDismantle() {
        finishPageInput()
        acceptsPaste = false
        pasteRequest = nil
        saveTimer?.invalidate()
        saveTimer = nil
        _ = flushAutoSave(triggerOCR: false)
        releaseEditingLockIfNeeded()
    }

    @discardableResult
    func flushAutoSave(
        quickNotes explicitQuickNotes: QuickNotes? = nil,
        triggerOCR: Bool = false,
        offerReminders: Bool = false,
        quiet: Bool = false
    ) -> String? {
        saveTimer?.invalidate()
        saveTimer = nil
        let qn = explicitQuickNotes ?? quickNotesOverride ?? JOATRuntime.shared.brain?.quickNotes

        if !JOATSettings.shared.notes.autoSavePages {
            controller.keepDraft()
        } else if triggerOCR {
            controller.saveAndSummarizeIfEnabled(quickNotes: qn)
        } else if controller.localSaveDirty {
            controller.saveLocalToDisk(quickNotes: qn, quiet: quiet)
        }
        return controller.noteId
    }

    /// Settles the page on explicit close (`Done`, navigating back, or `test_phone_brain_surfaces_and_prompts`):
    /// Clean up untouched pages or follow the page save and summary preferences.
    @discardableResult
    func closeAndSettle(quickNotes explicitQuickNotes: QuickNotes? = nil) -> String? {
        finishPageInput()
        let qn = explicitQuickNotes ?? quickNotesOverride ?? JOATRuntime.shared.brain?.quickNotes
        saveTimer?.invalidate()
        saveTimer = nil
        let result = controller.settleClose(
            shouldCleanupEmpty: shouldCleanupEmptyOnClose,
            userRenamedTitle: userRenamedTitle,
            quickNotes: qn
        )
        if !controller.saveFailed { releaseEditingLockIfNeeded() }
        return controller.saveFailed ? nil : result
    }

    func save(quickNotes: QuickNotes) -> String? {
        finishPageInput()
        controller.saveAndSummarizeIfEnabled(quickNotes: quickNotes)
        return controller.saveFailed ? nil : controller.noteId
    }

    func writeDraft() {
        _ = flushAutoSave(triggerOCR: false, quiet: false)
    }

    func discardDraft() {
        saveTimer?.invalidate()
        saveTimer = nil
        controller.localSaveDirty = false
        controller.visualDirtyForAI = false
        controller.isDirtySinceLastSummary = false
        releaseEditingLockIfNeeded()
    }

    deinit {
        saveTimer?.invalidate()
        let hadLock = didAcquireEditingLock
        let pid = controller.noteId
        let qnRef = quickNotesOverride
        // Dismantle already flushed synchronously. A delayed write from a
        // detached editor could replace edits made by its successor.
        if hadLock {
            DispatchQueue.main.async {
                (qnRef ?? JOATRuntime.shared.brain?.quickNotes)?.endEditingPage(pid)
            }
        }
    }

    // MARK: - 2D Layout, Non-Clipping Centering (>= 16 pt), & Zoom-Out `.pencilOnly` Guard

    // Keep the editable strokes in the canvas. Type displays the same drawing as a
    // bounded, noninteractive image, independent of PencilKit responder changes.
    private func refreshInkPresentation() {
        inkPresentation?.cancel()
        readOnlyInk.image = nil
        canvas.isHidden = false
        let drawing = controller.drawing
        guard !writing, !drawing.strokes.isEmpty else { return }
        let rect = drawing.bounds.integral.insetBy(dx: -2, dy: -2)
        guard rect.width.isFinite, rect.height.isFinite, !rect.isEmpty else { return }
        let scale = min(traitCollection.displayScale, 3072 / max(rect.width, rect.height))
        inkPresentation = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                var rendered: UIImage?
                UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                    rendered = drawing.image(from: rect, scale: scale)
                }
                return rendered
            }.value
            guard !Task.isCancelled, let self, !self.writing, let image else { return }
            self.readOnlyInk.frame = rect
            self.readOnlyInk.image = image
            self.canvas.isHidden = true
        }
    }

    private func applyMode(_ explicitMode: PageInputMode? = nil) {
        let activeMode = explicitMode ?? controller.mode
        guard appliedMode != activeMode else { return }
        if activeMode == .type {
            toolPicker.setVisible(false, forFirstResponder: canvas)
            canvas.resignFirstResponder()
        } else {
            textView.resignFirstResponder()
        }
        canvas.isUserInteractionEnabled = activeMode == .write
        textView.isUserInteractionEnabled = activeMode == .type
        scrollView.delaysContentTouches = activeMode == .write
        paperMenu.dismissMenu()
        pasteRequest = nil
        appliedMode = activeMode
        refreshInkPresentation()
        if activeMode == .write {
            selectionBeforeTyping = nil
        } else {
            toolInsetBottom = 0
            centrePage()
            // Type takes focus on touch. Focusing at the previous selection
            // here would scroll a panned page away from the visible paper.
        }
        updateZoomDrawingPolicy()
        if window != nil && activeMode == .write {
            toolPicker.setVisible(true, forFirstResponder: canvas)
            canvas.becomeFirstResponder()
        }
    }

    private func updateZoomDrawingPolicy() {
        guard fitScale > 0 else { return }
        let zoomedOut = scrollView.zoomScale < (fitScale * 0.75)
        let desiredPolicy: PKCanvasViewDrawingPolicy = zoomedOut ? .pencilOnly : .default
        scrollView.panGestureRecognizer.minimumNumberOfTouches = writing && !zoomedOut ? 2 : 1
        if canvas.drawingPolicy != desiredPolicy {
            canvas.drawingPolicy = desiredPolicy
            onZoomOutPencilOnlyChange?(zoomedOut)
        }
    }

    func setZoomScale(_ targetScale: CGFloat, animated: Bool = false) {
        let clamped: CGFloat
        if fitScale > 0 {
            clamped = CGFloat(NotesInsights.clampZoom(Double(targetScale), fit: Double(fitScale)))
        } else {
            clamped = max(0.25, min(targetScale, 4.0))
        }
        scrollView.setZoomScale(clamped, animated: animated)
        applyCanvasGeometry(size: controller.canvasSize, forceInitialFit: false)
        centrePage(size: controller.canvasSize)
        updateZoomDrawingPolicy()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Capture the old visible paper corner before UIKit changes the scroll bounds.
        let refitting = fitScale > 0 && lastViewportBoundsSize.width != bounds.width
        let oldCorner = refitting ? visibleCanvasRect().origin : nil
        scrollView.frame = bounds

        expandForText()

        let availableWidth = max(64, bounds.width - 32)
        let nextFit = availableWidth / PageStore.unitWidth
        let viewportChanged = lastViewportBoundsSize != bounds.size
        let isInitialFit = fitScale == 0
        lastViewportBoundsSize = bounds.size

        if abs(nextFit - fitScale) > 0.0001 {
            let relativeZoom: CGFloat = isInitialFit ? 1.0 : (scrollView.zoomScale / max(fitScale, 0.001))
            fitScale = nextFit
            let limits = NotesInsights.zoomLimits(fit: Double(nextFit))
            scrollView.minimumZoomScale = CGFloat(limits.min)
            scrollView.maximumZoomScale = CGFloat(limits.max)
            let targetZoom = CGFloat(NotesInsights.clampZoom(Double(nextFit * relativeZoom), fit: Double(nextFit)))
            scrollView.zoomScale = targetZoom
        }

        applyCanvasGeometry(size: controller.canvasSize, forceInitialFit: isInitialFit)
        if viewportChanged {
            centrePage(size: controller.canvasSize)
            if let corner = oldCorner {
                let inset = scrollView.contentInset
                let size = scrollView.contentSize
                let zoom = scrollView.zoomScale
                scrollView.contentOffset = CGPoint(
                    x: max(-inset.left, min(corner.x == 0 ? -inset.left : corner.x * zoom, size.width - bounds.width + inset.right)),
                    y: max(-inset.top, min(corner.y == 0 ? -inset.top : corner.y * zoom, size.height - bounds.height + inset.bottom))
                )
            }
            updateZoomDrawingPolicy()
            sharpenContent()
            revealCaret()
        }
    }

    private var textScene: PageTextScene {
        let font = PageStore.pageFont
        let cached = textBackground.scene
        let sameInk = sceneDrawing == controller.drawing && cached?.blocks.isEmpty == false
        if let cached, (sameInk || controller.textBlocks.isEmpty),
           sceneImages == controller.images, sceneFont == font,
           cached.blocks == controller.textBlocks {
            return cached
        }
        let scene = PageTextScene(blocks: controller.textBlocks, drawing: controller.drawing,
                                  images: controller.images, cachedInk: sameInk ? cached?.ink : nil,
                                  previous: sceneFont == font ? cached : nil)
        sceneDrawing = controller.drawing
        sceneImages = controller.images
        sceneFont = font
        textBackground.scene = scene
        textBackground.setNeedsDisplay()
        return scene
    }

    private var insertionOrigin: CGPoint {
        controller.activeBlock?.origin ?? pendingTap ?? controller.currentLayout.automaticOrigin(drawing: controller.drawing)
    }

    private func updateTextInsets() {
        let scene = textScene
        let active = scene.runs.first { $0.block.id == controller.activeID }
        let origin = insertionOrigin
        let width = active?.width ?? PageTextRun.width(at: origin.x)
        let inset = UIEdgeInsets(top: origin.y, left: origin.x, bottom: 20,
                                 right: max(0, controller.canvasSize.width - origin.x - width))
        if textView.textContainerInset != inset { textView.textContainerInset = inset }
        let exclusions = active?.exclusions ?? []
        if appliedExclusions != exclusions {
            appliedExclusions = exclusions
            textView.textContainer.exclusionPaths = exclusions.map { UIBezierPath(rect: $0) }
        }
        if textBackground.activeID != controller.activeID {
            textBackground.activeID = controller.activeID
            textBackground.setNeedsDisplay()
        }
        textBackground.isHidden = scene.runs.count == (active == nil ? 0 : 1)
        positionTextBackground()
    }

    // Only rasterize the visible portion of the page, even after a long paste.
    private func positionTextBackground() {
        guard !textBackground.isHidden, !bounds.isEmpty else { return }
        let visible = visibleCanvasRect()
        guard !textBackground.frame.contains(visible) || textBackground.frame.width > visible.width * 3 else { return }
        textBackground.frame = visible.insetBy(dx: -80, dy: -80).intersection(contentContainer.bounds)
        textBackground.setNeedsDisplay()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        positionTextBackground()
    }

    private func expandForText() {
        guard !controller.textBlocks.isEmpty else { return }
        let size = controller.canvasSize
        let scene = textScene
        let bottom = scene.bounds.isNull ? 0 : scene.bounds.maxY
        let right = scene.runs.map { $0.block.origin.x + $0.width }.max() ?? 0
        // A block starting at the right edge can extend onto the next sheet.
        // Measuring in the old sliver of space would grow the page vertically.
        let height = controller.activeID == nil || right > size.width ? 0 : textView.sizeThatFits(
            CGSize(width: size.width, height: .greatestFiniteMagnitude)).height
        controller.expandCanvasIfNeeded(typedHeight: max(height, bottom + 20), typedWidth: right)
        if size != controller.canvasSize {
            applyCanvasGeometry(size: controller.canvasSize, forceInitialFit: false)
        }
    }

    private func applyCanvasGeometry(size: CGSize, forceInitialFit: Bool) {
        let zoom = scrollView.zoomScale > 0 ? scrollView.zoomScale : 1.0
        let scaledSize = CGSize(width: size.width * zoom, height: size.height * zoom)

        contentContainer.bounds = CGRect(origin: .zero, size: size)
        contentContainer.center = CGPoint(x: scaledSize.width * 0.5, y: scaledSize.height * 0.5)

        let unscaledBounds = CGRect(origin: .zero, size: size)
        sheetLines.frame = unscaledBounds
        textView.frame = unscaledBounds
        updateTextInsets()
        imagesContainer.frame = unscaledBounds
        canvas.frame = unscaledBounds

        if scrollView.contentSize != scaledSize {
            scrollView.contentSize = scaledSize
        }
        centrePage(size: size)
        if forceInitialFit {
            scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        }
        updateZoomDrawingPolicy()
    }

    /// Strict `>= 16 pt` centering insets via `NotesInsights.canvasCenteringInset` (zero left-edge clipping!).
    private func centrePage(size explicitSize: CGSize? = nil) {
        let size = explicitSize ?? controller.canvasSize
        guard size.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        let zoom = scrollView.zoomScale
        let c = NotesInsights.canvasCenteringInset(
            scaledContent: (Double(size.width * zoom), Double(size.height * zoom)),
            scrollBounds: (Double(bounds.width), Double(max(32, bounds.height - toolInsetBottom))),
            minInset: 16.0
        )
        let inset = UIEdgeInsets(
            top: CGFloat(c.top),
            left: CGFloat(c.left),
            bottom: CGFloat(c.top) + toolInsetBottom,
            right: CGFloat(c.left)
        )
        if scrollView.contentInset != inset {
            scrollView.contentInset = inset
            scrollView.verticalScrollIndicatorInsets.bottom = toolInsetBottom
        }
    }

    func visibleCanvasRect() -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: controller.canvasSize)
        }
        let converted = scrollView.convert(scrollView.bounds, to: contentContainer)
        let fullCanvas = CGRect(origin: .zero, size: controller.canvasSize)
        let intersected = converted.intersection(fullCanvas)
        if !intersected.isNull && !intersected.isEmpty && intersected.width >= 48 && intersected.height >= 48 {
            return intersected
        }
        let clampedX = max(0, min(converted.origin.x, PageStore.maxCanvasWidth - PageStore.unitWidth))
        let clampedY = max(0, min(converted.origin.y, PageStore.maxCanvasHeight - PageStore.unitHeight))
        return CGRect(
            x: clampedX,
            y: clampedY,
            width: max(140, min(converted.width, PageStore.maxCanvasWidth)),
            height: max(140, min(converted.height, PageStore.maxCanvasHeight))
        )
    }

    // MARK: - Floating Image Subview Synchronization & 2D Gestures

    private func loadCachedImage(_ filename: String) -> UIImage? {
        if let cached = cachedDiskImages[filename] { return cached }
        let path = PageStore.directory.appendingPathComponent(filename).path
        guard let img = UIImage(contentsOfFile: path) else { return nil }
        cachedDiskImages[filename] = img
        return img
    }

    private func syncFloatingImageViews(images: [CanvasImageItem], selectedId: String?) {
        let sorted = images.sorted { ($0.zIndex, $0.id) < ($1.zIndex, $1.id) }
        let activeIds = Set(sorted.map(\.id))

        for (id, view) in imageViewMap where !activeIds.contains(id) {
            view.removeFromSuperview()
            imageViewMap.removeValue(forKey: id)
        }

        for item in sorted {
            let img = loadCachedImage(item.filename)
            let isSelected = (selectedId == item.id)
            let overlay: FloatingImageOverlayView
            if let existing = imageViewMap[item.id] {
                overlay = existing
                overlay.apply(item: item, image: img, selected: isSelected)
            } else {
                overlay = FloatingImageOverlayView(item: item, image: img)
                overlay.isSelectedImage = isSelected
                overlay.onMiniBarAction = { [weak self] action in
                    self?.performMiniBarAction(action, for: item.id)
                }
                imagesContainer.addSubview(overlay)
                imageViewMap[item.id] = overlay
            }
            imagesContainer.bringSubviewToFront(overlay)
        }
    }

    private func performMiniBarAction(_ action: FloatingImageOverlayView.MiniBarAction, for id: String) {
        switch action {
        case .bringFront:
            controller.bringImageToFront(id: id)
        case .duplicate:
            controller.duplicateImage(id: id)
        case .delete:
            controller.deleteImage(id: id)
        }
    }

    private func topmostImageOverlay(at containerPoint: CGPoint, includeHandlesAndBar: Bool) -> FloatingImageOverlayView? {
        let overlaysTopDown = floatingImageViews.reversed()
        let zoom = max(0.1, scrollView.zoomScale)
        for overlay in overlaysTopDown {
            let local = contentContainer.convert(containerPoint, to: overlay)
            if includeHandlesAndBar && overlay.isSelectedImage {
                if overlay.hitMiniBarAction(at: local) != nil { return overlay }
                if overlay.hitCorner(at: local, zoomScale: zoom) != nil { return overlay }
            }
            if overlay.bounds.contains(local) {
                return overlay
            }
        }
        return nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Apple Pencil strokes in `.write` mode ALWAYS pass straight through to PKCanvasView!
        if touch.type == .pencil && controller.mode == .write {
            return false
        }

        let pt = touch.location(in: contentContainer)
        let zoom = max(0.1, scrollView.zoomScale)

        if gestureRecognizer === paperTap || gestureRecognizer === paperPress {
            guard !writing, touch.tapCount <= 1,
                  topmostImageOverlay(at: pt, includeHandlesAndBar: true) == nil else { return false }
            if let view = touch.view, view === textView || view.isDescendant(of: textView) {
                guard gestureRecognizer === paperTap, textView.selectedRange.length == 0,
                      textView.markedTextRange == nil else { return false }
            }
            // Focus and keyboard layout can move the scroll view before touch-up.
            // Keep the original point in unscaled page coordinates.
            paperTouchPoint = pt
            selectionAtTouchDown = textView.selectedRange
            return true
        }

        if gestureRecognizer === imageTapGesture {
            if topmostImageOverlay(at: pt, includeHandlesAndBar: true) != nil {
                return true
            }
            // In Type the same touch must reach UITextView, including the start
            // of a long press. Deselect without claiming the text gesture.
            if !writing {
                if controller.selectedImageId != nil { controller.selectedImageId = nil }
                return false
            }
            return controller.selectedImageId != nil
        }

        if gestureRecognizer === imagePanGesture {
            guard let selId = controller.selectedImageId,
                  let overlay = imageViewMap[selId] else {
                return false
            }
            let local = contentContainer.convert(pt, to: overlay)
            if overlay.hitMiniBarAction(at: local) != nil {
                return false
            }
            return overlay.hitCorner(at: local, zoomScale: zoom) != nil || overlay.bounds.contains(local)
        }

        if gestureRecognizer === imagePinchGesture {
            guard let selId = controller.selectedImageId,
                  let overlay = imageViewMap[selId] else {
                return false
            }
            let local = contentContainer.convert(pt, to: overlay)
            return overlay.bounds.insetBy(dx: -32, dy: -32).contains(local)
        }

        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === paperTap && otherGestureRecognizer is UITapGestureRecognizer)
            || (otherGestureRecognizer === paperTap && gestureRecognizer is UITapGestureRecognizer)
    }

    @objc private func handlePaperTap(_ sender: UITapGestureRecognizer) {
        guard !writing, acceptsPaste else { return }
        let point = paperTouchPoint ?? sender.location(in: contentContainer)
        if let hit = textScene.hit(at: point), hit.block.id == controller.activeID {
            // Keep UIKit's word selection, handles and menu on the active block.
            guard textView.selectedRange.length == 0,
                  textView.selectedRange == selectionAtTouchDown || textView.selectedRange.location == 0 else { return }
        }
        placeText(at: point)
    }

    @objc private func handlePaperPress(_ sender: UILongPressGestureRecognizer) {
        guard sender.state == .began, acceptsPaste, !writing else { return }
        let point = paperTouchPoint ?? sender.location(in: contentContainer)
        placeText(at: point)
        guard textView.isFirstResponder, let caret = textView.selectedTextRange?.start else { return }
        if !controller.activeText.isEmpty,
           let word = textView.tokenizer.rangeEnclosingPosition(
               caret, with: .word, inDirection: UITextDirection.storage(.forward)) {
            textView.selectedTextRange = word
        }
        let rect = textView.caretRect(for: caret)
        paperMenu.presentEditMenu(with: UIEditMenuConfiguration(
            identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.midY)))
    }

    func placeText(at point: CGPoint) {
        guard !writing, acceptsPaste, !controller.draftUnreadable else { return }
        finishPageInput()
        pasteRequest = nil
        controller.selectedImageId = nil
        let hit = textScene.hit(at: point)
        if let hit {
            if controller.activeID != hit.block.id {
                controller.activateText(hit.block.id)
            }
        } else {
            let line = textView.font?.lineHeight ?? PageStore.pageFont.lineHeight
            let anchor = PageTextBlock.bounded(CGPoint(x: point.x, y: point.y - line / 2))
            // An empty target is transient. Moving it must not add a blank block,
            // change undo history or dirty a saved note.
            controller.activateText(nil, at: anchor)
        }
        textView.layoutIfNeeded()
        if window != nil && !textView.isFirstResponder { textView.becomeFirstResponder() }
        if hit != nil,
           let position = textView.closestPosition(to: textView.convert(point, from: contentContainer)),
           textView.offset(from: textView.beginningOfDocument, to: position) != textView.selectedRange.location {
            textView.selectedTextRange = textView.textRange(from: position, to: position)
        }
        revealCaret()
    }

    @objc private func handleImageTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let pt = recognizer.location(in: contentContainer)

        if let selId = controller.selectedImageId,
           let selectedOverlay = imageViewMap[selId] {
            let local = contentContainer.convert(pt, to: selectedOverlay)
            if let action = selectedOverlay.hitMiniBarAction(at: local) {
                performMiniBarAction(action, for: selId)
                return
            }
        }

        if let hit = topmostImageOverlay(at: pt, includeHandlesAndBar: false) {
            controller.selectedImageId = hit.itemId
            if controller.mode == .type {
                textView.resignFirstResponder()
            }
        } else if controller.selectedImageId != nil {
            controller.selectedImageId = nil
        }
    }

    @objc private func handleImagePan(_ recognizer: UIPanGestureRecognizer) {
        let zoom = max(0.1, scrollView.zoomScale)
        switch recognizer.state {
        case .began:
            guard let selId = controller.selectedImageId,
                  let overlay = imageViewMap[selId],
                  let item = controller.images.first(where: { $0.id == selId }) else {
                activeManipulation = nil
                return
            }
            let pt = recognizer.location(in: contentContainer)
            let local = contentContainer.convert(pt, to: overlay)
            if let corner = overlay.hitCorner(at: local, zoomScale: zoom) {
                let aspect = item.frame.width > 0 ? (item.frame.height / item.frame.width) : 0.75
                activeManipulation = .resizeCorner(
                    id: selId,
                    corner: corner,
                    initialFrame: item.frame,
                    aspect: max(0.1, aspect)
                )
            } else {
                activeManipulation = .move(id: selId, initialFrame: item.frame)
            }

        case .changed:
            guard let manip = activeManipulation else { return }
            let delta = recognizer.translation(in: contentContainer)
            switch manip {
            case .move(let id, let initial):
                let candidate = initial.offsetBy(dx: delta.x, dy: delta.y)
                controller.setPreviewImageFrame(id: id, frame: candidate)
            case .resizeCorner(let id, let corner, let initial, let aspect):
                let resized = Self.aspectLockedFrame(
                    initial: initial,
                    corner: corner,
                    delta: delta,
                    aspect: aspect
                )
                controller.setPreviewImageFrame(id: id, frame: resized)
            }

        case .ended, .cancelled:
            guard let manip = activeManipulation else { return }
            activeManipulation = nil
            switch manip {
            case .move(let id, let initial):
                if let current = controller.images.first(where: { $0.id == id })?.frame {
                    controller.moveImage(id: id, from: initial, to: current)
                }
            case .resizeCorner(let id, _, let initial, _):
                if let current = controller.images.first(where: { $0.id == id })?.frame {
                    controller.resizeImage(id: id, from: initial, to: current)
                }
            }

        default:
            break
        }
    }

    @objc private func handleImagePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            guard let selId = controller.selectedImageId,
                  let item = controller.images.first(where: { $0.id == selId }) else {
                pinchInitialFrame = nil
                return
            }
            pinchInitialFrame = (selId, item.frame)

        case .changed:
            guard let start = pinchInitialFrame else { return }
            let factor = max(0.2, min(recognizer.scale, 6.0))
            let newW = max(PageStore.minImageDimension, start.frame.width * factor)
            let newH = max(PageStore.minImageDimension, start.frame.height * factor)
            let candidate = CGRect(
                x: start.frame.midX - newW * 0.5,
                y: start.frame.midY - newH * 0.5,
                width: newW,
                height: newH
            )
            controller.setPreviewImageFrame(id: start.id, frame: candidate)

        case .ended, .cancelled:
            guard let start = pinchInitialFrame else { return }
            pinchInitialFrame = nil
            if let current = controller.images.first(where: { $0.id == start.id })?.frame {
                controller.resizeImage(id: start.id, from: start.frame, to: current)
            }

        default:
            break
        }
    }

    private static func aspectLockedFrame(
        initial: CGRect,
        corner: FloatingImageOverlayView.Corner,
        delta: CGPoint,
        aspect: CGFloat
    ) -> CGRect {
        let minSide = PageStore.minImageDimension
        let rawWidth: CGFloat
        switch corner {
        case .topRight, .bottomRight:
            rawWidth = initial.width + delta.x
        case .topLeft, .bottomLeft:
            rawWidth = initial.width - delta.x
        }
        let nextW = max(minSide, min(PageStore.maxCanvasWidth, rawWidth))
        let nextH = max(minSide, min(PageStore.maxCanvasHeight, (nextW * aspect).rounded()))

        switch corner {
        case .bottomRight:
            return CGRect(x: initial.minX, y: initial.minY, width: nextW, height: nextH)
        case .bottomLeft:
            return CGRect(x: initial.maxX - nextW, y: initial.minY, width: nextW, height: nextH)
        case .topRight:
            return CGRect(x: initial.minX, y: initial.maxY - nextH, width: nextW, height: nextH)
        case .topLeft:
            return CGRect(x: initial.maxX - nextW, y: initial.maxY - nextH, width: nextW, height: nextH)
        }
    }

    // MARK: - Text, Image Paste, Scroll & PencilKit Delegates

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        selectionBeforeTyping = textView.selectedRange
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !syncingFromController else { return }
        // Locally typed characters are already in UIKit. Avoid reapplying all ink and photos
        // or changing the marked range during keyboard composition.
        syncingFromController = true
        controller.updateTypedText(textView.text, origin: insertionOrigin,
                                   selectionBefore: selectionBeforeTyping, selectionAfter: textView.selectedRange)
        representedID = controller.activeID
        syncingFromController = false
        selectionBeforeTyping = nil
        // Cut All and backspacing the final character leave a live insertion
        // point. Keep it on the same sheet without adding whitespace to the note.
        let inset = textView.textContainerInset
        pendingTap = controller.activeText.isEmpty ? CGPoint(x: inset.left, y: inset.top) : nil
        if textView.markedTextRange == nil { updateTextInsets() }
        scheduleQuietAutoSave()
        notifyUndoState()
        expandForText()
        revealCaret()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        // Selection callbacks can precede touch-up and include a transient
        // offset zero. Scrolling here moves the page under the user's finger.
        guard !syncingFromController, !writing, textView.markedTextRange == nil,
              representedID == controller.activeID, textView.text == controller.activeText else { return }
        controller.restoredSelection = textView.selectedRange
    }

    private func revealCaret() {
        // An empty UITextView reports position zero until the user places the first line.
        // Revealing that placeholder on keyboard presentation scrolls a panned sheet home.
        guard !writing, !controller.activeText.isEmpty || pendingTap != nil,
              textView.isFirstResponder, textView.markedTextRange == nil,
              !scrollView.isDragging, !scrollView.isZooming, !scrollView.isDecelerating,
              let range = textView.selectedTextRange, range.isEmpty else { return }
        let caret = textView.convert(textView.caretRect(for: range.end), to: scrollView)
        scrollView.scrollRectToVisible(caret.insetBy(dx: -16, dy: -24), animated: false)
    }

    func insert(images: [UIImage], text: String = "", selection: NSRange? = nil) {
        guard acceptsPaste, !controller.draftUnreadable else { return }
        paperMenu.dismissMenu()
        let clean = text.replacingOccurrences(of: "\u{FFFC}", with: "")
        // Write's toolbar appends to the last block. Type always uses the
        // selected block or the empty target that the user placed.
        if writing && !clean.isEmpty {
            finishPageInput()
            controller.activateText(controller.textBlocks.last?.id)
        }
        let current = controller.activeText
        let range = writing ? NSRange(location: current.utf16.count, length: 0) : (selection ?? textView.selectedRange)
        if !clean.isEmpty && (textView.markedTextRange != nil || Range(range, in: current) == nil) {
            onImportError?("Finish editing and choose an insertion point before pasting.")
            return
        }
        if !images.isEmpty {
            let before = controller.images.count
            controller.insertImages(images, visibleCanvasRect: visibleCanvasRect())
            if controller.images.count - before != images.count {
                onImportError?("Some photos couldn’t be stored. Check available storage and try again.")
            }
        }
        guard !clean.isEmpty, let indices = Range(range, in: current) else { return }
        let visible = visibleCanvasRect()
        if writing { pendingTap = nil }
        if current.isEmpty, pendingTap == nil, !visible.contains(insertionOrigin) {
            // Toolbar paste after panning in Write must use the visible sheet.
            pendingTap = CGPoint(x: visible.minX + 25, y: visible.minY + 20)
        }
        let separator = writing && !current.isEmpty && !current.hasSuffix("\n") ? "\n" : ""
        let replacement = separator + clean
        let result = current.replacingCharacters(in: indices, with: replacement)
        let after = NSRange(location: range.location + replacement.utf16.count, length: 0)
        let anchor = insertionOrigin
        controller.selectedImageId = nil
        writing = false
        controller.updateTypedText(result, origin: anchor, selectionBefore: range, selectionAfter: after)
        pendingTap = nil
        textView.selectedRange = after
        if window != nil { textView.becomeFirstResponder() }
        revealCaret()
    }

    func pasteItems(_ providers: [NSItemProvider], onFailure: ((String) -> Void)? = nil) {
        guard acceptsPaste, !controller.draftUnreadable else { return }
        pasteRequest = nil
        guard !providers.isEmpty, providers.allSatisfy({ !$0.registeredTypeIdentifiers.isEmpty }) else {
            onFailure?("Couldn’t read the copied item. Copy text or a photo and try again.")
            return
        }
        let request = UUID()
        pasteRequest = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.pasteRequest == request else { return }
            self.pasteRequest = nil
            if !self.controller.settledClose { onFailure?("Paste took too long. Try copying again.") }
        }
        if textView.markedTextRange != nil { textView.unmarkText() }
        let original = controller.typedText
        let target = controller.activeID
        let mode = controller.mode
        let range = textView.selectedRange
        let tap = pendingTap
        final class Found: @unchecked Sendable {
            let lock = NSLock()
            var items: [PageStore.Pasted?]
            init(_ count: Int) { items = Array(repeating: nil, count: count) }
        }
        let found = Found(providers.count)
        let group = DispatchGroup()
        for (i, provider) in providers.enumerated() {
            group.enter()
            PageStore.load(provider, preferText: mode == .type) { item in
                found.lock.lock()
                found.items[i] = item
                found.lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                var images: [UIImage] = []
                var words: [String] = []
                for item in found.items {
                    switch item {
                    case .image(let image): images.append(image)
                    case .text(let text): words.append(text)
                    case nil: break
                    }
                }
                // Never read a newer clipboard or overwrite edits made while providers loaded.
                guard let self, self.acceptsPaste, self.pasteRequest == request, !self.controller.settledClose else { return }
                self.pasteRequest = nil
                guard self.controller.activeID == target, self.controller.typedText == original,
                      self.controller.mode == mode,
                      self.pendingTap == tap, mode == .write || self.textView.selectedRange == range else {
                    onFailure?("The insertion point changed. Tap Paste again.")
                    return
                }
                guard images.count + words.count == providers.count,
                      !images.isEmpty || words.contains(where: { !$0.isEmpty }) else {
                    onFailure?("Couldn’t read the copied item. Copy text or a photo and try again.")
                    return
                }
                self.insert(images: images, text: words.joined(separator: "\n"), selection: range)
            }
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentContainer
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centrePage()
        positionTextBackground()
        updateZoomDrawingPolicy()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        centrePage()
        updateZoomDrawingPolicy()
        sharpenContent()
    }

    fileprivate func sharpenContent() {
        let scale = traitCollection.displayScale * min(max(scrollView.zoomScale, 0.75), 2.5)
        func apply(_ view: UIView) {
            if view is SheetLines { return }
            view.contentScaleFactor = scale
            view.setNeedsDisplay()
            view.subviews.forEach(apply)
        }
        apply(textView)
        textBackground.contentScaleFactor = scale
        textBackground.setNeedsDisplay()
    }

    fileprivate func finishPageInput() {
        guard acceptsPaste, !controller.draftUnreadable else { return }
        if writing {
            captureInk()
        } else if textView.markedTextRange != nil {
            textView.unmarkText()
        }
    }

    private func captureInk() {
        guard acceptsPaste, !controller.draftUnreadable, !settingDrawing,
              canvas.drawing != controller.drawing else { return }
        // Use the same layout path as undo and redo. The equality check in
        // syncFromController keeps the live drawing under PencilKit's control.
        controller.applyDrawing(canvas.drawing)
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !settingDrawing, canvasView.drawing != controller.drawing else { return }
        captureInk()
        if !writing { refreshInkPresentation() }
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        captureInk()
        guard toolPicker.selectedToolItem is PKToolPickerEraserItem, let ink = lastInk else { return }
        toolPicker.selectedToolItem = ink
        Log.add("notebook: eraser lifted, back to \(ink.identifier)")
    }

    func toolPickerSelectedToolItemDidChange(_ toolPicker: PKToolPicker) {
        if toolPicker.selectedToolItem is PKToolPickerInkingItem {
            lastInk = toolPicker.selectedToolItem
        }
    }

    func toolPickerFramesObscuredDidChange(_ toolPicker: PKToolPicker) {
        guard writing else { return }
        let obscured = toolPicker.frameObscured(in: self)
        toolInsetBottom = obscured.isNull ? 0 : max(0, bounds.maxY - obscured.minY)
        centrePage()
    }

    #if DEBUG
    func debugZoom(_ factor: CGFloat) {
        guard fitScale > 0 else { return }
        setZoomScale(fitScale * factor, animated: false)
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        sharpenContent()
        Log.add("debug: page zoom \(String(format: "%.2f", scrollView.zoomScale)) (fit \(String(format: "%.2f", fitScale)))")
    }

    func debugSelectEraser() {
        guard let eraser = toolPicker.toolItems.first(where: { $0 is PKToolPickerEraserItem }) else { return }
        toolPicker.selectedToolItem = eraser
        Log.add("debug: eraser picked")
    }
    #endif
}

// MARK: - 2D Multi-Sheet Warm Stationery & Dashed Boundary Guides (`SheetLines`)

final class SheetLines: UIView {
    var template: PaperTemplate = .ruled {
        didSet { if template != oldValue { setNeedsLayout() } }
    }

    private let patternLayer = CAShapeLayer()
    private let marginLayer = CAShapeLayer()
    private let breaks = CAShapeLayer()
    private var numbers: [UILabel] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = PageStore.stationeryColor
        isUserInteractionEnabled = false
        isAccessibilityElement = false

        patternLayer.fillColor = nil
        marginLayer.fillColor = nil
        breaks.fillColor = nil
        breaks.lineWidth = 1
        breaks.lineDashPattern = [6, 4]

        layer.addSublayer(patternLayer)
        layer.addSublayer(marginLayer)
        layer.addSublayer(breaks)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let height = bounds.height
        let unitW = PageStore.unitWidth
        let unitH = PageStore.unitHeight
        let cols = max(1, Int(round(width / unitW)))
        let rows = max(1, Int(round(height / unitH)))
        guard width > 0, height > 0 else { return }

        patternLayer.frame = bounds
        marginLayer.frame = bounds
        breaks.frame = bounds

        switch template {
        case .ruled:
            let rulesPath = UIBezierPath()
            let ruleSpacing: CGFloat = 28
            let topMargin: CGFloat = 56
            let bottomMargin: CGFloat = 36
            for r in 0..<rows {
                let baseY = CGFloat(r) * unitH
                var y = topMargin
                while y <= unitH - bottomMargin {
                    rulesPath.move(to: CGPoint(x: 0, y: baseY + y))
                    rulesPath.addLine(to: CGPoint(x: width, y: baseY + y))
                    y += ruleSpacing
                }
            }
            patternLayer.path = rulesPath.cgPath
            patternLayer.fillColor = nil
            patternLayer.strokeColor = UIColor(red: 0.66, green: 0.73, blue: 0.82, alpha: 0.52).cgColor
            patternLayer.lineWidth = 0.75

            let marginPath = UIBezierPath()
            for c in 0..<cols {
                let mx = CGFloat(c) * unitW + 52
                marginPath.move(to: CGPoint(x: mx, y: 0))
                marginPath.addLine(to: CGPoint(x: mx, y: height))
            }
            marginLayer.path = marginPath.cgPath
            marginLayer.strokeColor = UIColor(red: 0.84, green: 0.58, blue: 0.58, alpha: 0.38).cgColor
            marginLayer.lineWidth = 0.85

        case .dotGrid:
            let dotsPath = CGMutablePath()
            let step: CGFloat = 24
            let dotSize: CGFloat = 2.0
            let half = dotSize * 0.5
            for r in 0..<rows {
                let baseY = CGFloat(r) * unitH
                for c in 0..<cols {
                    let baseX = CGFloat(c) * unitW
                    var y: CGFloat = step
                    while y <= unitH - 16 {
                        var x: CGFloat = step
                        while x <= unitW - 16 {
                            dotsPath.addEllipse(in: CGRect(x: baseX + x - half, y: baseY + y - half, width: dotSize, height: dotSize))
                            x += step
                        }
                        y += step
                    }
                }
            }
            patternLayer.path = dotsPath
            patternLayer.strokeColor = nil
            patternLayer.fillColor = UIColor(red: 0.56, green: 0.61, blue: 0.68, alpha: 0.52).cgColor
            marginLayer.path = nil

        case .squareGrid:
            let gridPath = UIBezierPath()
            let step: CGFloat = 24
            var x: CGFloat = step
            while x < width {
                gridPath.move(to: CGPoint(x: x, y: 0))
                gridPath.addLine(to: CGPoint(x: x, y: height))
                x += step
            }
            var y: CGFloat = step
            while y < height {
                gridPath.move(to: CGPoint(x: 0, y: y))
                gridPath.addLine(to: CGPoint(x: width, y: y))
                y += step
            }
            patternLayer.path = gridPath.cgPath
            patternLayer.fillColor = nil
            patternLayer.strokeColor = UIColor(red: 0.68, green: 0.74, blue: 0.80, alpha: 0.42).cgColor
            patternLayer.lineWidth = 0.6
            marginLayer.path = nil

        case .blank:
            patternLayer.path = nil
            marginLayer.path = nil
        }

        // Dashed 2D sheet-boundary guides (both horizontal AND vertical `612 × 792 pt` boundaries)
        let breakPath = UIBezierPath()
        if rows > 1 {
            for r in 1..<rows {
                let y = CGFloat(r) * unitH
                breakPath.move(to: CGPoint(x: 0, y: y))
                breakPath.addLine(to: CGPoint(x: width, y: y))
            }
        }
        if cols > 1 {
            for c in 1..<cols {
                let x = CGFloat(c) * unitW
                breakPath.move(to: CGPoint(x: x, y: 0))
                breakPath.addLine(to: CGPoint(x: x, y: height))
            }
        }
        breaks.path = breakPath.cgPath
        breaks.strokeColor = UIColor(red: 0.60, green: 0.58, blue: 0.54, alpha: 0.45).cgColor

        let totalSheets = rows * cols
        while numbers.count < totalSheets {
            let label = UILabel()
            label.font = .preferredFont(forTextStyle: .caption2)
            label.textColor = UIColor(red: 0.48, green: 0.46, blue: 0.42, alpha: 0.85)
            addSubview(label)
            numbers.append(label)
        }
        for (idx, label) in numbers.enumerated() {
            guard totalSheets >= 2 && idx < totalSheets else {
                label.isHidden = true
                continue
            }
            let r = idx / cols
            let c = idx % cols
            label.isHidden = false
            label.text = cols == 1 ? "\(r + 1)" : "\(r + 1)·\(c + 1)"
            label.sizeToFit()
            label.frame.origin = CGPoint(
                x: CGFloat(c + 1) * unitW - label.frame.width - 14,
                y: CGFloat(r + 1) * unitH - label.frame.height - 8
            )
        }
    }
}

// MARK: - SwiftUI Canvas Bridge (`PageCanvas`)

final class PageHandle {
    weak var view: PageView?
}

struct PageCanvas: UIViewRepresentable {
    @ObservedObject var controller: PageEditorController
    let shouldCleanupEmptyOnClose: Bool
    let userRenamedTitle: Bool
    let handle: PageHandle
    let onImportError: (String) -> Void
    let onZoomOutPencilOnlyChange: (Bool) -> Void

    func makeUIView(context: Context) -> PageView {
        if let quickNotes = JOATRuntime.shared.brain?.quickNotes {
            Notebook.recoverDraft(quickNotes: quickNotes, except: .some(controller.noteId))
        }
        let view = PageView(controller: controller)
        view.shouldCleanupEmptyOnClose = shouldCleanupEmptyOnClose
        view.userRenamedTitle = userRenamedTitle
        view.onImportError = onImportError
        view.onZoomOutPencilOnlyChange = onZoomOutPencilOnlyChange
        handle.view = view
        return view
    }

    func updateUIView(_ view: PageView, context: Context) {
        view.shouldCleanupEmptyOnClose = shouldCleanupEmptyOnClose
        view.userRenamedTitle = userRenamedTitle
        view.onImportError = onImportError
        view.onZoomOutPencilOnlyChange = onZoomOutPencilOnlyChange
        handle.view = view
    }

    /// Rotation or view hierarchy rebuild NEVER triggers OCR or summary LLM calls!
    static func dismantleUIView(_ uiView: PageView, coordinator: ()) {
        MainActor.assumeIsolated {
            uiView.flushLocalOnDismantle()
        }
    }
}

// MARK: - Apple Pencil & iPhone Duo Page Editor (`PageEditorView`)

struct PageEditorView: View {
    private let initialNoteId: String?
    private let embedded: Bool
    private let onDone: (String?) -> Void
    private let wasInitiallyEmpty: Bool

    @StateObject private var controller: PageEditorController
    @ObservedObject private var settings = JOATSettings.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var pageTitle: String
    @State private var titleDraft: String
    @State private var userRenamedTitle = false
    @State private var editingTitlePopover = false
    @State private var handle = PageHandle()
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var showingInspector = false
    @State private var isReadingHandwriting = false
    @State private var isZoomedOutPencilOnly = false
    @State private var confirmClose = false
    @State private var savedConfirmationFlash = false
    @State private var exportItem: ExportShareItem?
    @State private var copiedBanner: String?
    @State private var debugWidth: CGFloat?
    @Environment(\.dismiss) private var dismiss

    init(
        noteId: String?,
        typed: String = "",
        drawing: PKDrawing = PKDrawing(),
        embedded: Bool = false,
        onDone: @escaping (String?) -> Void = { _ in }
    ) {
        self.initialNoteId = noteId
        self.embedded = embedded
        self.onDone = onDone

        let existingNote = noteId.flatMap { id in
            JOATRuntime.shared.brain?.quickNotes.savedNotes.first(where: { $0.id == id })
        }

        let resolvedTyped: String
        let resolvedDrawing: PKDrawing
        let resolvedUnsaved: Bool

        #if DEBUG
        let start = noteId == nil ? Notebook.debugStart : nil
        Notebook.debugStart = nil
        if let start {
            resolvedTyped = start.typed
            resolvedDrawing = start.drawing
            resolvedUnsaved = true
        } else {
            resolvedTyped = !typed.isEmpty ? typed : (existingNote?.typed ?? "")
            resolvedDrawing = !drawing.strokes.isEmpty ? drawing : (noteId.map(PageStore.load) ?? PKDrawing())
            resolvedUnsaved = false
        }
        #else
        resolvedTyped = !typed.isEmpty ? typed : (existingNote?.typed ?? "")
        resolvedDrawing = !drawing.strokes.isEmpty ? drawing : (noteId.map(PageStore.load) ?? PKDrawing())
        resolvedUnsaved = false
        #endif

        let mintedId = noteId ?? UUID().uuidString.lowercased()

        let defaultTitle = existingNote.flatMap { $0.title.isEmpty ? nil : $0.title }
            ?? QuickNotes.pageClockTitle()
        _pageTitle = State(initialValue: defaultTitle)
        _titleDraft = State(initialValue: defaultTitle)

        let resolvedTemplate: PaperTemplate
        if let existingNote {
            resolvedTemplate = PaperTemplate.resolve(
                existingNote.paperTemplate,
                isLegacySaved: existingNote.paperTemplate == nil
            )
        } else {
            resolvedTemplate = PaperTemplate.resolve(JOATSettings.shared.notes.defaultPaperTemplate)
        }

        _controller = StateObject(wrappedValue: PageEditorController(
            noteId: mintedId,
            typedText: resolvedTyped,
            drawing: resolvedDrawing,
            template: resolvedTemplate,
            unsaved: resolvedUnsaved
        ))

        let hasExistingImages = noteId.map { !PageStore.imageNames($0).isEmpty } ?? false
        let hasExistingParagraphs = !(existingNote?.paragraphs ?? []).isEmpty
        self.wasInitiallyEmpty = resolvedTyped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && resolvedDrawing.strokes.isEmpty
            && !hasExistingImages
            && !hasExistingParagraphs
    }

    private var activeNoteId: String { controller.noteId }

    var body: some View {
        Group {
            if embedded {
                editorSurface
            } else {
                NavigationStack {
                    editorSurface
                }
            }
        }
        .confirmationDialog("Unsaved page changes", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Save and Close") {
                performExplicitSave()
                if !controller.saveFailed { closeModal() }
            }
            Button("Keep Draft") { closeModal() }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: settings.notes.autoSavePages) { _, enabled in
            if enabled && controller.localSaveDirty { controller.saveLocalToDisk() }
        }
        .sheet(isPresented: $showingInspector) {
            PageInspectorSheet(noteId: activeNoteId, handle: handle)
        }
        .sheet(item: $exportItem) { item in
            ExportActivitySheet(url: item.url)
        }
        .overlay(alignment: .bottom) {
            if let copiedBanner {
                CopiedToastBanner(message: copiedBanner)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: pickedPhotos) { _, newItems in
            guard !newItems.isEmpty else { return }
            loadPickedPhotos(newItems)
        }
        .onAppear {
            isReadingHandwriting = Notebook.reading.contains(activeNoteId)
            if initialNoteId == nil, let qn = JOATRuntime.shared.brain?.quickNotes {
                qn.ensureBlankPage(id: activeNoteId, paperTemplate: controller.template.rawValue)
            }
            refreshTitleFromStore()
        }
        .onDisappear {
            let settledId: String?
            if let view = handle.view {
                settledId = view.closeAndSettle()
            } else {
                settledId = controller.settleClose(
                    shouldCleanupEmpty: wasInitiallyEmpty,
                    userRenamedTitle: userRenamedTitle
                )
            }
            if embedded {
                onDone(settledId)
                JOATRuntime.shared.notes.reload()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notebook.readingChangedNotification)) { _ in
            isReadingHandwriting = Notebook.reading.contains(activeNoteId)
            refreshTitleFromStore()
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: Notebook.debugDone)) { _ in closeModal() }
        .onReceive(NotificationCenter.default.publisher(for: Notebook.debugWidth)) { note in
            debugWidth = note.object as? CGFloat
        }
        .onReceive(NotificationCenter.default.publisher(for: Notebook.debugDrop)) { _ in
            if !embedded { dismiss() }
        }
        #endif
    }

    private var isCompactLandscape: Bool { verticalSizeClass == .compact }

    private var editorSurface: some View {
        VStack(spacing: 0) {
            if isCompactLandscape {
                compactLandscapeTopBar
            } else {
                primaryActionTopBar
                Divider()
                stationeryControlStrip
            }
            Divider()
            if controller.draftUnreadable {
                Text("The draft could not be opened. The saved page is read-only.").foregroundStyle(.red)
            } else if controller.saveFailed {
                Button("Page couldn’t be saved. Check storage and tap to retry.") {
                    performExplicitSave()
                }
                .font(.callout).foregroundStyle(.red)
            }
            if controller.localSaveDirty && !settings.notes.autoSavePages {
                Text("Unsaved draft").font(.caption).foregroundStyle(.secondary)
            }
            PageInsightCard(
                noteId: activeNoteId,
                handle: handle,
                isCompactLandscape: isCompactLandscape
            ) {
                openInspector()
            }
            ZStack(alignment: .top) {
                PageCanvas(
                    controller: controller,
                    shouldCleanupEmptyOnClose: wasInitiallyEmpty,
                    userRenamedTitle: userRenamedTitle,
                    handle: handle,
                    onImportError: showCopiedBanner,
                    onZoomOutPencilOnlyChange: { zoomedOut in
                        if isZoomedOutPencilOnly != zoomedOut {
                            isZoomedOutPencilOnly = zoomedOut
                        }
                    }
                )
                .frame(maxWidth: debugWidth ?? .infinity, maxHeight: .infinity)
                .disabled(controller.draftUnreadable)

                if isZoomedOutPencilOnly && controller.mode == .write {
                    Text(UIPencilInteraction.prefersPencilOnlyDrawing
                         ? "Zoomed out · Drag to pan."
                         : "Zoomed out · Drag to pan. Zoom in to draw with a finger.")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
        }
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        handle.view?.finishPageInput()
                        if controller.localSaveDirty && !settings.notes.autoSavePages { confirmClose = true }
                        else { closeModal() }
                    }
                        .fontWeight(.semibold)
                }
            }
            ToolbarItem(placement: .principal) {
                Button {
                    titleDraft = pageTitle
                    editingTitlePopover = true
                } label: {
                    HStack(spacing: 5) {
                        Text(pageTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "pencil")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.5), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Rename page \(pageTitle)")
                .popover(isPresented: $editingTitlePopover) {
                    renamePopoverContent
                        .presentationCompactAdaptation(.popover)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    controller.undo()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!controller.canUndo)

                Button {
                    controller.redo()
                } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!controller.canRedo)

                Button {
                    openInspector()
                } label: {
                    Label("AI Insights & Prep", systemImage: isReadingHandwriting ? "sparkles.rectangle.stack" : "sparkles")
                        .symbolEffect(.pulse, isActive: isReadingHandwriting)
                }

                Menu {
                    Button {
                        copyPageAll()
                    } label: {
                        Label("Copy All", systemImage: "doc.on.doc")
                    }
                    if !controller.typedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            showCopiedBanner(NoteClipboard.copy(controller.typedText, label: "Typed Text"))
                        } label: {
                            Label("Copy Typed Text", systemImage: "text.alignleft")
                        }
                    }
                    Divider()
                    ForEach([NoteExportFormat.markdown, .plainText, .pdf]) { fmt in
                        Button {
                            exportCurrentPage(format: fmt)
                        } label: {
                            Label(fmt.menuTitle, systemImage: fmt.icon)
                        }
                    }
                } label: {
                    Label("Share / Export", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    /// Compact `40 pt` landscape bar merging mode, stationery, photo, paste, `AI Summary`, and `Save`
    /// inside horizontal safe-area margins so the Dynamic Island never clips controls.
    private var compactLandscapeTopBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Picker("Input Mode", selection: $controller.mode) {
                    Text("Write").tag(PageInputMode.write)
                    Text("Type").tag(PageInputMode.type)
                }
                .pickerStyle(.segmented)
                .frame(width: 118)

                Menu {
                    Section("Paper Template") {
                        ForEach(PaperTemplate.allCases) { option in
                            Button {
                                applyTemplate(option)
                            } label: {
                                Label(
                                    option.title,
                                    systemImage: controller.template == option ? "checkmark" : option.icon
                                )
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: controller.template.icon)
                            .font(.caption.weight(.semibold))
                        Text(controller.template.shortTitle)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                }

                PhotosPicker(
                    selection: $pickedPhotos,
                    maxSelectionCount: 6,
                    matching: .images
                ) {
                    Image(systemName: "photo.badge.plus")
                        .font(.subheadline.weight(.medium))
                        .padding(6)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .accessibilityLabel("Insert photo")

                PasteButton(supportedContentTypes: [.image, .plainText, .rtf]) { providers in
                    handle.view?.pasteItems(providers, onFailure: showCopiedBanner)
                }
                .labelStyle(.iconOnly)

                Button {
                    settings.notes.autoSummarizeOnSave.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.bold))
                        Text("AI on Save")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(settings.notes.autoSummarizeOnSave ? .white : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(
                            settings.notes.autoSummarizeOnSave
                                ? JoatTheme.accent
                                : Color.secondary.opacity(0.16)
                        )
                    )
                }
                .buttonStyle(.plain)

                Button {
                    performExplicitSave()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: savedConfirmationFlash ? "checkmark" : "arrow.down.doc.fill")
                            .font(.caption2.weight(.bold))
                        Text(savedConfirmationFlash ? "Saved" : "Save")
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(JoatTheme.accent))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: .command)
                .accessibilityLabel("Save page")
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 40)
        .safeAreaPadding(.horizontal)
        .background(.ultraThinMaterial)
    }

    /// Unified Top Row: `[Write | Type] | AI Summary (emerald toggle) | Save`
    private var primaryActionTopBar: some View {
        HStack(spacing: 8) {
            Picker("Input Mode", selection: $controller.mode) {
                Text("Write").tag(PageInputMode.write)
                Text("Type").tag(PageInputMode.type)
            }
            .pickerStyle(.segmented)
            .frame(width: 132)

            Spacer(minLength: 4)

            Button {
                settings.notes.autoSummarizeOnSave.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.bold))
                    Text("AI on Save")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(settings.notes.autoSummarizeOnSave ? .white : .secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(
                            settings.notes.autoSummarizeOnSave
                                ? JoatTheme.accent
                                : Color.secondary.opacity(0.16)
                        )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("AI Summary on Save: \(settings.notes.autoSummarizeOnSave ? "On" : "Off")")

            Button {
                performExplicitSave()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: savedConfirmationFlash ? "checkmark" : "arrow.down.doc.fill")
                        .font(.caption.weight(.bold))
                    Text(savedConfirmationFlash ? "Saved" : "Save")
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(Capsule().fill(JoatTheme.accent))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("s", modifiers: .command)
            .accessibilityLabel("Save page")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
    }

    private var stationeryControlStrip: some View {
        HStack(spacing: 10) {
            Menu {
                Section("Paper Template") {
                    ForEach(PaperTemplate.allCases) { option in
                        Button {
                            applyTemplate(option)
                        } label: {
                            Label(
                                option.title,
                                systemImage: controller.template == option ? "checkmark" : option.icon
                            )
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: controller.template.icon)
                    Text(controller.template.shortTitle)
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: Capsule())
            }
            .accessibilityLabel("Paper template: \(controller.template.title)")

            Text("\(Int(controller.canvasSize.width / PageStore.unitWidth))×\(Int(controller.canvasSize.height / PageStore.unitHeight)) sheets")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            PhotosPicker(
                selection: $pickedPhotos,
                maxSelectionCount: 6,
                matching: .images
            ) {
                Image(systemName: "photo.badge.plus")
                    .font(.body.weight(.medium))
                    .padding(7)
                    .background(.quaternary.opacity(0.6), in: Circle())
            }
            .accessibilityLabel("Insert photo")

            PasteButton(supportedContentTypes: [.image, .plainText, .rtf]) { providers in
                handle.view?.pasteItems(providers, onFailure: showCopiedBanner)
            }
            .labelStyle(.titleOnly)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    private var renamePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Page Title")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Page title", text: $titleDraft)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 230)
                .submitLabel(.done)
                .onSubmit { commitRename() }
            HStack {
                Button("Cancel") {
                    editingTitlePopover = false
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Save") {
                    commitRename()
                }
                .buttonStyle(.borderedProminent)
                .disabled(titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }

    private func openInspector() {
        if controller.localSaveDirty {
            guard settings.notes.autoSavePages else {
                showCopiedBanner("Save the page to use Insights and Prep.")
                return
            }
            controller.saveLocalToDisk()
        }
        guard !controller.saveFailed else { return }
        showingInspector = true
    }

    private func performExplicitSave() {
        handle.view?.finishPageInput()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        controller.saveAndSummarizeIfEnabled(quickNotes: JOATRuntime.shared.brain?.quickNotes)
        JOATRuntime.shared.notes.reload()
        guard !controller.saveFailed else {
            savedConfirmationFlash = false
            return
        }
        savedConfirmationFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            savedConfirmationFlash = false
        }
    }

    private func currentVoiceNoteSnapshot() -> QuickNotes.VoiceNote {
        if var stored = JOATRuntime.shared.brain?.quickNotes.savedNotes.first(where: { $0.id == activeNoteId }) {
            stored.typed = controller.typedText
            stored.paperTemplate = controller.template.rawValue
            if controller.isDirtySinceLastSummary { stored.summaryStale = true }
            if controller.visualDirtyForAI { stored.needsOCR = true }
            stored.paragraphs = QuickNotes.pageParagraphs(typed: controller.typedText, handwriting: stored.handwriting)
            return stored
        }
        let now = Date()
        return QuickNotes.VoiceNote(
            id: activeNoteId,
            title: pageTitle,
            state: "saved",
            created: now,
            updated: now,
            paragraphs: QuickNotes.pageParagraphs(typed: controller.typedText, handwriting: nil),
            page: true,
            typed: controller.typedText,
            paperTemplate: controller.template.rawValue
        )
    }

    private func copyPageAll() {
        let snap = currentVoiceNoteSnapshot()
        let md = NoteExporter.markdown(for: snap, includeCues: settings.notes.aiCuesEnabled)
        showCopiedBanner(NoteClipboard.copy(md, label: "All"))
    }

    private func exportCurrentPage(format: NoteExportFormat) {
        let snap = currentVoiceNoteSnapshot()
        guard !controller.draftUnreadable else { return }
        if let url = try? NoteExporter.exportVoiceNote(
            snap,
            format: format,
            includeCues: settings.notes.aiCuesEnabled,
            pageSnapshot: (controller.drawing, controller.currentLayout)
        ) {
            exportItem = ExportShareItem(url: url)
        } else {
            showCopiedBanner("Export failed. Check available storage and try again.")
        }
    }

    private func showCopiedBanner(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedBanner = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) {
                    copiedBanner = nil
                }
            }
        }
    }

    private func commitRename() {
        let cleaned = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            editingTitlePopover = false
            return
        }
        let capped = String(cleaned.prefix(120))
        guard let qn = JOATRuntime.shared.brain?.quickNotes,
              qn.renameNote(activeNoteId, to: capped) else {
            editingTitlePopover = false
            showCopiedBanner("Couldn’t save the title. Check storage and try again.")
            return
        }
        pageTitle = capped
        userRenamedTitle = true
        editingTitlePopover = false
    }

    private func applyTemplate(_ newTemplate: PaperTemplate) {
        controller.template = newTemplate
    }

    private func refreshTitleFromStore() {
        guard !userRenamedTitle,
              let stored = JOATRuntime.shared.brain?.quickNotes.savedNotes.first(where: { $0.id == activeNoteId }),
              !stored.title.isEmpty,
              stored.title != pageTitle else { return }
        pageTitle = stored.title
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) {
        Task { @MainActor in
            var loaded: [UIImage] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    loaded.append(image)
                }
            }
            guard !controller.settledClose, pickedPhotos == items else { return }
            pickedPhotos.removeAll()
            if loaded.count != items.count { showCopiedBanner("Some photos couldn’t be loaded.") }
            if !loaded.isEmpty {
                if let view = handle.view {
                    view.insert(images: loaded)
                } else {
                    controller.insertImages(loaded, visibleCanvasRect: CGRect(origin: .zero, size: controller.canvasSize))
                }
            }
        }
    }

    private func closeModal() {
        let settledId: String?
        if let qn = JOATRuntime.shared.brain?.quickNotes {
            if let view = handle.view {
                settledId = view.closeAndSettle(quickNotes: qn)
            } else {
                settledId = controller.settleClose(
                    shouldCleanupEmpty: wasInitiallyEmpty,
                    userRenamedTitle: userRenamedTitle,
                    quickNotes: qn
                )
            }
        } else {
            controller.keepDraft()
            settledId = activeNoteId
        }
        guard !controller.saveFailed || controller.draftUnreadable else { return }
        onDone(settledId)
        dismiss()
    }
}

// MARK: - Inline Page Insights Card (summary, key points, todos)

struct PageInsightCard: View {
    let noteId: String
    let handle: PageHandle
    var isCompactLandscape: Bool = false
    let openInspector: () -> Void

    @ObservedObject private var notesModel = JOATRuntime.shared.notes
    @ObservedObject private var ai = OnPhoneAI.shared
    @State private var portraitExpanded = true
    @State private var landscapeUserExpanded = false
    @State private var reading = false
    @State private var summarizing = false
    @State private var problem: String?
    @State private var copiedBanner: String?

    private var expanded: Bool {
        isCompactLandscape ? landscapeUserExpanded : portraitExpanded
    }

    private var quickNotes: QuickNotes? { JOATRuntime.shared.brain?.quickNotes }
    private var note: QuickNotes.VoiceNote? { notesModel.voice.first(where: { $0.id == noteId }) }

    private var status: NotesInsights.Status {
        let n = note
        let summary = (n?.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContent = !(n?.paragraphs ?? []).isEmpty || (handle.view?.hasAnyContent ?? false)
        return NotesInsights.status(
            reading: reading,
            summarizing: summarizing,
            configured: quickNotes?.insightsConfigured ?? ai.anyConfigured,
            hasSummary: !summary.isEmpty,
            stale: n?.summaryStale == true,
            hasContent: hasContent
        )
    }

    var body: some View {
        let n = note
        let summary = (n?.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let points = n?.keyPoints ?? []
        let todos = n?.todos ?? []
        let hasInsights = !summary.isEmpty || !points.isEmpty || !todos.isEmpty
        let shouldShow = NotesInsights.shouldShowInlineEditorCard(
            hasSummary: !summary.isEmpty,
            hasKeyPoints: !points.isEmpty,
            hasTodos: !todos.isEmpty,
            reading: reading,
            summarizing: summarizing
        )

        Group {
            if shouldShow {
                let s = status
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if s.inFlight {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: s == .noKey ? "key.slash" : "sparkles")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(s == .noKey ? Color.orange : JoatTheme.accent)
                        }
                        Text(headerText(s, hasInsights: hasInsights))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(s == .noKey ? Color.orange : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let copiedBanner {
                            Text(copiedBanner)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(JoatTheme.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(JoatTheme.accent.opacity(0.14), in: Capsule())
                        }
                        if hasInsights, let n {
                            Menu {
                                if !summary.isEmpty {
                                    Button {
                                        flashCopied(NoteClipboard.copy(summary, label: "Summary"))
                                    } label: {
                                        Label("Copy Summary", systemImage: "doc.on.doc")
                                    }
                                }
                                if !points.isEmpty {
                                    Button {
                                        let bullets = points.map { "• \($0)" }.joined(separator: "\n")
                                        flashCopied(NoteClipboard.copy(bullets, label: "Key Points"))
                                    } label: {
                                        Label("Copy Key Points", systemImage: "list.bullet")
                                    }
                                }
                                if let hw = n.handwriting?.trimmingCharacters(in: .whitespacesAndNewlines), !hw.isEmpty {
                                    Button {
                                        flashCopied(NoteClipboard.copy(hw, label: "Handwriting Text"))
                                    } label: {
                                        Label("Copy Handwriting Text", systemImage: "pencil.and.outline")
                                    }
                                }
                                if let typed = n.typed?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
                                    Button {
                                        flashCopied(NoteClipboard.copy(typed, label: "Typed Text"))
                                    } label: {
                                        Label("Copy Typed Text", systemImage: "text.alignleft")
                                    }
                                }
                                Button {
                                    let all = NoteExporter.markdown(for: n, includeCues: JOATSettings.shared.notes.aiCuesEnabled)
                                    flashCopied(NoteClipboard.copy(all, label: "All"))
                                } label: {
                                    Label("Copy All", systemImage: "square.on.square")
                                }
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.footnote.weight(.semibold))
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Copy insights")
                        }
                        Button(action: openInspector) {
                            Image(systemName: "ellipsis.circle")
                                .font(.body)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("AI Insights & Prep")
                        if hasInsights || s == .noKey {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    if isCompactLandscape {
                                        landscapeUserExpanded.toggle()
                                    } else {
                                        portraitExpanded.toggle()
                                    }
                                }
                            } label: {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(expanded ? "Collapse summary" : "Expand summary")
                        }
                    }

                    if expanded, hasInsights {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                if !summary.isEmpty {
                                    Text(summary)
                                        .font(.callout)
                                        .foregroundStyle(n?.summaryStale == true ? .secondary : .primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                                if !points.isEmpty {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("KEY POINTS").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                                        ForEach(points, id: \.self) { p in
                                            Text("•  \(p)")
                                                .font(.footnote)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                                if !todos.isEmpty {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("NEXT STEPS").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                                        ForEach(todos, id: \.self) { t in
                                            Text("☐  \(t)")
                                                .font(.footnote)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 190)
                        .fixedSize(horizontal: false, vertical: true)
                    } else if !expanded, !summary.isEmpty {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }

                    if expanded, s == .noKey {
                        Text(s.label)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let problem, !s.inFlight, expanded {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(JoatTheme.card)
                .overlay(alignment: .bottom) { Divider() }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: Notebook.readingChangedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: QuickNotes.insightsChangedNotification)) { _ in refresh() }
    }

    private func headerText(_ s: NotesInsights.Status, hasInsights: Bool) -> String {
        switch s {
        case .readingHandwriting, .summarizing: return s.label
        case .noKey: return "No AI key — summaries are off"
        case .ready: return "AI summary"
        case .stale: return "AI summary · tap Save to update"
        case .pending, .empty: return hasInsights ? "AI summary" : s.label
        }
    }

    private func refresh() {
        reading = Notebook.reading.contains(noteId)
        summarizing = quickNotes?.isSummarizing(noteId) ?? false
        problem = Notebook.readProblems[noteId] ?? quickNotes?.insightProblems[noteId]
        notesModel.reload()
    }

    private func flashCopied(_ text: String) {
        copiedBanner = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                copiedBanner = nil
            }
        }
    }
}

// MARK: - Sparkles AI Insights & Prep Inspector (`PageInspectorSheet`)

private struct InspectorOfferItem: Identifiable {
    let id = UUID()
    let offer: QuickNotes.ReminderOffer
}

struct PageInspectorSheet: View {
    let noteId: String
    let handle: PageHandle

    @ObservedObject private var notesModel = JOATRuntime.shared.notes
    @ObservedObject private var ai = OnPhoneAI.shared
    @State private var isReading = false
    @State private var isSummarizing = false
    @State private var isFindingReminders = false
    @State private var statusMessage = ""
    @State private var reminderOfferItem: InspectorOfferItem?
    @State private var choosingPrep = false
    @State private var exportItem: ExportShareItem?
    @State private var copiedBanner: String?
    @Environment(\.dismiss) private var dismiss

    private var quickNotes: QuickNotes? { JOATRuntime.shared.brain?.quickNotes }
    private var note: QuickNotes.VoiceNote? {
        notesModel.voice.first(where: { $0.id == noteId })
            ?? quickNotes?.savedNotes.first(where: { $0.id == noteId })
    }
    private var currentDrawing: PKDrawing {
        handle.view?.currentDrawing ?? PageStore.load(noteId)
    }
    private var hasInk: Bool { !currentDrawing.strokes.isEmpty || PageStore.hasInk(noteId) }
    private var hasImages: Bool {
        if let view = handle.view {
            return !view.controller.images.isEmpty
        }
        return !PageStore.imageNames(noteId).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                handwritingSection
                typedTextSection
                overviewSection
                if let pts = note?.keyPoints, !pts.isEmpty {
                    Section {
                        ForEach(pts, id: \.self) { point in
                            Label(point, systemImage: "circle.fill")
                                .font(.callout)
                                .labelStyle(.titleOnly)
                                .textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text("Key Points")
                            Spacer()
                            Button("Copy Key Points") {
                                let bullets = pts.map { "• \($0)" }.joined(separator: "\n")
                                showCopied(NoteClipboard.copy(bullets, label: "Key Points"))
                            }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
                remindersSection
                prepSection
                if !statusMessage.isEmpty {
                    Section {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Page Insights & Prep")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let n = note {
                        Menu {
                            Button {
                                let md = NoteExporter.markdown(for: n, includeCues: JOATSettings.shared.notes.aiCuesEnabled)
                                showCopied(NoteClipboard.copy(md, label: "All"))
                            } label: {
                                Label("Copy All", systemImage: "doc.on.doc")
                            }
                            Divider()
                            ForEach([NoteExportFormat.markdown, .plainText, .pdf]) { fmt in
                                Button {
                                    _ = handle.view?.flushAutoSave(triggerOCR: false)
                                    if let url = try? NoteExporter.exportVoiceNote(
                                        n,
                                        format: fmt,
                                        includeCues: JOATSettings.shared.notes.aiCuesEnabled
                                    ) {
                                        exportItem = ExportShareItem(url: url)
                                    } else {
                                        showCopied("Export failed. Check available storage and try again.")
                                    }
                                } label: {
                                    Label(fmt.menuTitle, systemImage: fmt.icon)
                                }
                            }
                        } label: {
                            Label("Share / Export", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let copiedBanner {
                    CopiedToastBanner(message: copiedBanner)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onAppear {
                isReading = Notebook.reading.contains(noteId)
                notesModel.reload()
            }
            .onReceive(NotificationCenter.default.publisher(for: Notebook.readingChangedNotification)) { _ in
                isReading = Notebook.reading.contains(noteId)
                notesModel.reload()
            }
            .sheet(item: $exportItem) { item in
                ExportActivitySheet(url: item.url)
            }
            .sheet(item: $reminderOfferItem) { item in
                ReminderReviewSheet(offer: item.offer) { receipt in
                    statusMessage = receipt
                }
            }
            .sheet(isPresented: $choosingPrep) {
                let label = (note?.title.isEmpty == false) ? "“\(note!.title)”" : "this page"
                PrepTargetPicker(what: label) { target in
                    addPageToPrep(target: target)
                }
            }
        }
    }

    @ViewBuilder
    private var handwritingSection: some View {
        Section {
            if isReading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Reading handwriting & images…")
                        .foregroundStyle(.secondary)
                }
            } else if let hw = note?.handwriting, !hw.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Extracted text (\(hw.count) chars)", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    Text(hw)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            } else if note?.handwriting == "" {
                Text("Last scan found no handwritten or slide words.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if hasInk || hasImages {
                Text("Handwriting and floating images are read when you save with AI Summary enabled, or tap below to read now.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("Write with Apple Pencil or insert a slide photo to extract searchable text.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !ai.visionConfigured {
                Text("Add a Gemini or Claude API key in Home to enable vision OCR.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Button {
                triggerManualOCR()
            } label: {
                Label(
                    (note?.handwriting != nil) ? "Re-read handwriting now" : "Read handwriting now",
                    systemImage: "text.viewfinder"
                )
            }
            .disabled(isReading || (!hasInk && !hasImages) || !ai.visionConfigured)
        } header: {
            HStack {
                Text("Handwriting & Slide OCR")
                Spacer()
                if let hw = note?.handwriting, !hw.isEmpty {
                    Button("Copy Handwriting Text") {
                        showCopied(NoteClipboard.copy(hw, label: "Handwriting Text"))
                    }
                    .font(.caption.weight(.semibold))
                    .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private var typedTextSection: some View {
        let currentTyped = (handle.view?.typedText ?? note?.typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentTyped.isEmpty {
            Section {
                Text(currentTyped)
                    .font(.callout)
                    .textSelection(.enabled)
            } header: {
                HStack {
                    Text("Typed Notes")
                    Spacer()
                    Button("Copy Typed Text") {
                        showCopied(NoteClipboard.copy(currentTyped, label: "Typed Text"))
                    }
                    .font(.caption.weight(.semibold))
                    .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private var overviewSection: some View {
        Section {
            if let summary = note?.summary, !summary.isEmpty {
                Text(summary)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            Button {
                triggerSummary()
            } label: {
                if isSummarizing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Summarizing page…")
                    }
                } else {
                    Label(
                        (note?.summary?.isEmpty == false) ? "Re-summarize page" : "Summarize page",
                        systemImage: "sparkles"
                    )
                }
            }
            .disabled(isSummarizing)
        } header: {
            HStack {
                Text("AI Overview")
                Spacer()
                if let summary = note?.summary, !summary.isEmpty {
                    Button("Copy Summary") {
                        showCopied(NoteClipboard.copy(summary, label: "Summary"))
                    }
                    .font(.caption.weight(.semibold))
                    .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private var remindersSection: some View {
        Section("Next Steps & Reminders") {
            if let todos = note?.todos, !todos.isEmpty {
                ForEach(todos, id: \.self) { todo in
                    Text("□ \(todo)")
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
            Button {
                findReminders()
            } label: {
                if isFindingReminders {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Finding reminders…")
                    }
                } else {
                    Label("Find reminders in this page", systemImage: "checklist")
                }
            }
            .disabled(isFindingReminders)
        }
    }

    @ViewBuilder
    private var prepSection: some View {
        Section("Conversation Prep") {
            Button {
                _ = handle.view?.flushAutoSave(triggerOCR: false)
                notesModel.reload()
                let text = (note?.paragraphs ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    statusMessage = hasInk || hasImages
                        ? "Tap “Read handwriting now” first so your handwritten notes can be added to Prep."
                        : "Type or write something on this page before adding it to Prep."
                    return
                }
                choosingPrep = true
            } label: {
                Label("Add to Prep…", systemImage: "doc.text.magnifyingglass")
            }
        }
    }

    private func triggerManualOCR() {
        guard let qn = quickNotes else { return }
        _ = handle.view?.flushAutoSave(quickNotes: qn, triggerOCR: false)
        let drawing = currentDrawing
        statusMessage = ""
        isReading = true
        Notebook.read(noteId, drawing, quickNotes: qn) { result in
            isReading = false
            notesModel.reload()
            switch result {
            case .success(let text):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                statusMessage = clean.uppercased() == "NONE" || clean.isEmpty
                    ? "No handwritten words were found on this page."
                    : "Handwriting read (\(clean.count) chars) and added to page transcript."
            case .failure(let failure):
                statusMessage = MacLink.explain(failure)
            }
        }
    }

    private func triggerSummary() {
        guard let qn = quickNotes else { return }
        _ = handle.view?.flushAutoSave(quickNotes: qn, triggerOCR: false)
        isSummarizing = true
        statusMessage = ""
        qn.summarize(noteId) { receipt in
            isSummarizing = false
            statusMessage = receipt
            notesModel.reload()
        }
    }

    private func findReminders() {
        guard let qn = quickNotes else { return }
        _ = handle.view?.flushAutoSave(quickNotes: qn, triggerOCR: false)
        isFindingReminders = true
        statusMessage = ""
        qn.proposeReminders(noteId) { offer, why in
            isFindingReminders = false
            if let offer {
                reminderOfferItem = InspectorOfferItem(offer: offer)
            } else {
                statusMessage = why
            }
        }
    }

    private func addPageToPrep(target: String?) {
        guard let n = note else { return }
        let text = n.paragraphs.joined(separator: "\n")
        guard !text.isEmpty else { return }
        let prep = JOATRuntime.shared.prep
        guard prep.addText(
            text,
            title: n.title.isEmpty ? "Page" : n.title,
            source: "Notebook page",
            to: target
        ) else { statusMessage = prep.status; return }
        let targetName = target.flatMap { id in prep.notes.first(where: { $0.id == id })?.title } ?? "a new prep note"
        statusMessage = "Added to \(targetName)."
    }

    private func showCopied(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedBanner = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) {
                    copiedBanner = nil
                }
            }
        }
    }
}

#if DEBUG
// MARK: - Simulator Debug Hooks (`JOAT_DEBUG_PAGE=1`, `JOAT_UITEST=1`)

extension Notebook {
    static let debugOpen = Notification.Name("joat.debug.page.open")
    static let debugDone = Notification.Name("joat.debug.page.done")
    static let debugWidth = Notification.Name("joat.debug.page.width")
    static let debugDrop = Notification.Name("joat.debug.page.drop")
    static var debugStart: (typed: String, drawing: PKDrawing)?

    static func debugDrawing(_ lines: [String], top: CGFloat) -> PKDrawing {
        let font = CTFontCreateWithName("SnellRoundhand" as CFString, 30, nil)
        let ink = PKInk(.pen, color: .black)
        var strokes: [PKStroke] = []
        for (row, line) in lines.enumerated() {
            let chars = Array(line.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            CTFontGetGlyphsForCharacters(font, chars, &glyphs, chars.count)
            var advances = [CGSize](repeating: .zero, count: glyphs.count)
            CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
            var x: CGFloat = 20
            let baseline = top + CGFloat(row) * 48
            for (glyph, advance) in zip(glyphs, advances) {
                var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: x, ty: baseline)
                if let path = CTFontCreatePathForGlyph(font, glyph, &flip) {
                    var points: [CGPoint] = []
                    func flush() {
                        if points.count > 1 {
                            let ctrl = points.enumerated().map { i, p in
                                PKStrokePoint(
                                    location: p,
                                    timeOffset: TimeInterval(i) * 0.01,
                                    size: CGSize(width: 2.5, height: 2.5),
                                    opacity: 1,
                                    force: 1,
                                    azimuth: 0,
                                    altitude: .pi / 2
                                )
                            }
                            strokes.append(PKStroke(ink: ink, path: PKStrokePath(controlPoints: ctrl, creationDate: Date())))
                        }
                        points = []
                    }
                    path.applyWithBlock { element in
                        let e = element.pointee
                        switch e.type {
                        case .moveToPoint: flush(); points.append(e.points[0])
                        case .addLineToPoint: points.append(e.points[0])
                        case .addQuadCurveToPoint: points.append(e.points[0]); points.append(e.points[1])
                        case .addCurveToPoint: points.append(e.points[0]); points.append(e.points[1]); points.append(e.points[2])
                        case .closeSubpath: if let first = points.first { points.append(first) }
                        @unknown default: break
                        }
                    }
                    flush()
                }
                x += advance.width
            }
        }
        return PKDrawing(strokes: strokes)
    }

    static func debugSnapshot(_ name: String) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.keyWindow else { Log.add("debug: no window"); return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                window.layer.render(in: context.cgContext)
            }
            for other in scene.windows where other !== window && !other.isHidden && other.windowLevel >= window.windowLevel {
                other.drawHierarchy(in: other.frame, afterScreenUpdates: false)
            }
        }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("debug-\(name).png")
        try? image.pngData()?.write(to: url)
        Log.add("debug: snapshot \(name)")
    }

    static func findCanvas(in view: UIView) -> PKCanvasView? {
        if let canvas = view as? PKCanvasView { return canvas }
        for sub in view.subviews { if let canvas = findCanvas(in: sub) { return canvas } }
        return nil
    }

    static func debugTiles(_ drawing: PKDrawing) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for (i, jpg) in PageStore.pngTiles(drawing).enumerated() {
            try? jpg.write(to: dir.appendingPathComponent("debug-tile-\(i).jpg"))
        }
    }

    static func listenForSnaps() {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in
                Notebook.snapCount += 1
                Notebook.debugSnapshot("ui-\(Notebook.snapCount)")
            }
        }, "com.joat.debug.snap" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in
                PageView.open?.debugSelectEraser()
            }
        }, "com.joat.debug.eraser" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in Notebook.debugCopySlide() }
        }, "com.joat.debug.copyslide" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in
                UIPasteboard.general.string = "Learning rate: start at 0.01"
                Log.add("debug: copied text")
            }
        }, "com.joat.debug.copytext" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in NotificationCenter.default.post(name: Notebook.debugWidth, object: CGFloat(300)) }
        }, "com.joat.debug.narrow" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in NotificationCenter.default.post(name: Notebook.debugWidth, object: nil) }
        }, "com.joat.debug.wide" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in NotificationCenter.default.post(name: Notebook.debugDrop, object: nil) }
        }, "com.joat.debug.drop" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in PageView.open?.debugZoom(0.5) }
        }, "com.joat.debug.zoomout" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in PageView.open?.debugZoom(1) }
        }, "com.joat.debug.zoomfit" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in PageView.open?.debugZoom(8) }
        }, "com.joat.debug.zoomin" as CFString, nil, .deliverImmediately)
        Log.add("debug: UI test pictures on")
    }
    private static var snapCount = 0

    static func debugCopySlide() {
        let slides = [
            ("Week 3: Gradient Descent", ["Pick a learning rate", "Step against the gradient", "Stop when the loss flattens"]),
            ("Choosing the learning rate", ["Too small: slow", "Too big: it never settles"]),
            ("When the learning rate is too high", ["The loss bounces instead of falling", "Halve it and try again"])
        ]
        let (title, points) = slides[slideCount % slides.count]
        slideCount += 1
        let size = CGSize(width: 1280, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(red: 0.08, green: 0.15, blue: 0.3, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            (title as NSString).draw(
                at: CGPoint(x: 80, y: 80),
                withAttributes: [.font: UIFont.boldSystemFont(ofSize: 64), .foregroundColor: UIColor.white]
            )
            for (i, point) in points.enumerated() {
                ("•  " + point as NSString).draw(
                    at: CGPoint(x: 100, y: 240 + CGFloat(i) * 90),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 44), .foregroundColor: UIColor.white]
                )
            }
        }
        UIPasteboard.general.setItems([[UTType.png.identifier: png]])
        Log.add("debug: copied slide \(slideCount): \(title)")
    }
    private static var slideCount = 0

    static func debugRun() {
        let drawing = debugDrawing(["Send Liam the slide deck", "on Friday at 3 pm", "Book design review room"], top: 140)
        debugStart = ("Design review, Tuesday", drawing)
        debugTiles(drawing)
        NotificationCenter.default.post(name: debugOpen, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { debugSnapshot("1-editor") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NotificationCenter.default.post(name: debugDone, object: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { debugSnapshot("2-list") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { debugSnapshot("3-list-later") }
    }
}
#endif
