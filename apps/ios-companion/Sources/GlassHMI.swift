import Foundation

// MARK: - Strict Firmware UTF-8 & Bounds Helpers

enum G2DisplayLimits {
    static let canvasWidth = 576
    static let canvasHeight = 288
    static let maxContainers = 12
    static let maxTextContainers = 8
    static let maxListContainers = 4
    static let maxImageContainers = 4
    static let maxCreateTextBytes = 999
    static let maxUpdateTextBytes = 1_999
    static let maxListItems = 20
    static let maxListItemBytes = 63
    static let maxContainerNameBytes = 15
    static let maxMenuItems = 10
    static let maxMenuSubItems = 5
    static let maxMenuLabelBytes = 31
    static let widgetId = 11417
}

enum G2UTF8 {
    static func fit(_ text: String, maxBytes: Int, ellipsis: String = "…") -> String {
        guard maxBytes > 0 else { return "" }
        let cleaned = text.replacingOccurrences(of: "\0", with: "")
        if cleaned.utf8.count <= maxBytes { return cleaned }
        let ellipsisBytes = ellipsis.utf8.count
        guard maxBytes > ellipsisBytes else {
            return prefixBytes(cleaned, maxBytes: maxBytes)
        }
        let budget = maxBytes - ellipsisBytes
        var cut = prefixBytes(cleaned, maxBytes: budget)
        if cut.contains("\n"), let lastBreak = cut.lastIndex(of: "\n") {
            let prefixLen = cut.distance(from: cut.startIndex, to: lastBreak)
            if prefixLen > cut.count / 2 {
                cut = String(cut[..<lastBreak])
            }
        }
        return cut.trimmingCharacters(in: .whitespacesAndNewlines) + ellipsis
    }

    static func fitTail(_ text: String, maxBytes: Int, ellipsis: String = "…") -> String {
        guard maxBytes > 0 else { return "" }
        let cleaned = text.replacingOccurrences(of: "\0", with: "")
        if cleaned.utf8.count <= maxBytes { return cleaned }
        let ellipsisBytes = ellipsis.utf8.count
        guard maxBytes > ellipsisBytes else {
            return suffixBytes(cleaned, maxBytes: maxBytes)
        }
        let budget = maxBytes - ellipsisBytes
        let tail = suffixBytes(cleaned, maxBytes: budget)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ellipsis + tail
    }

    static func sanitizeContainerName(_ raw: String, fallback: String = "c") -> String {
        let stripped = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = stripped.isEmpty ? fallback : stripped
        let fitted = prefixBytes(candidate, maxBytes: G2DisplayLimits.maxContainerNameBytes)
        if !fitted.isEmpty { return fitted }
        let fb = prefixBytes(fallback, maxBytes: G2DisplayLimits.maxContainerNameBytes)
        return fb.isEmpty ? "c" : fb
    }

    static func sanitizeMenuLabel(_ raw: String, fallback: String = "Item") -> String {
        let stripped = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = stripped.isEmpty ? fallback : stripped
        let fitted = fit(candidate, maxBytes: G2DisplayLimits.maxMenuLabelBytes)
        if !fitted.isEmpty { return fitted }
        let fb = fit(fallback, maxBytes: G2DisplayLimits.maxMenuLabelBytes)
        return fb.isEmpty ? "Item" : fb
    }

    static func fitListItem(_ raw: String) -> String {
        fit(raw, maxBytes: G2DisplayLimits.maxListItemBytes)
    }

    private static func prefixBytes(_ s: String, maxBytes: Int) -> String {
        var out = ""
        var used = 0
        for ch in s {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }

    private static func suffixBytes(_ s: String, maxBytes: Int) -> String {
        var reversedChars: [Character] = []
        var used = 0
        for ch in s.reversed() {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            reversedChars.append(ch)
            used += n
        }
        return String(reversedChars.reversed())
    }
}

// MARK: - Typed G2 EvenHub Page & Container Specifications

struct G2TextContainerSpec: Equatable {
    var id: Int
    var name: String
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    var content: String
    var textColor: Int? = nil
    var borderWidth: Int = 0
    var borderColor: Int = 0
    var borderRadius: Int = 0
    var paddingLength: Int = 0
    var isEventCapture: Bool = false

    var layoutSignature: String {
        "T:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height):\(borderWidth):\(borderColor):\(borderRadius):\(paddingLength):\(isEventCapture)"
    }

    func toWireParameters() -> [String: Any] {
        var dict: [String: Any] = [
            "containerId": max(1, id),
            "containerName": G2UTF8.sanitizeContainerName(name),
            "xPosition": max(0, min(G2DisplayLimits.canvasWidth - 1, x)),
            "yPosition": max(0, min(G2DisplayLimits.canvasHeight - 1, y)),
            "width": max(1, min(G2DisplayLimits.canvasWidth - max(0, x), width)),
            "height": max(1, min(G2DisplayLimits.canvasHeight - max(0, y), height)),
            "content": G2UTF8.fit(content.isEmpty ? " " : content, maxBytes: G2DisplayLimits.maxCreateTextBytes),
            "borderWidth": max(0, min(5, borderWidth)),
            "borderColor": max(0, min(15, borderColor)),
            "borderRadius": max(0, min(10, borderRadius)),
            "paddingLength": max(0, min(32, paddingLength)),
            "isEventCapture": isEventCapture,
        ]
        if let textColor {
            dict["textColor"] = max(0, min(4, textColor))
        }
        return dict
    }
}

struct G2ListContainerSpec: Equatable {
    var id: Int
    var name: String
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    var items: [String]
    var itemWidth: Int = 0
    var isItemSelectBorderEnabled: Bool = true
    var borderWidth: Int = 0
    var borderColor: Int = 0
    var borderRadius: Int = 0
    var paddingLength: Int = 0
    var isEventCapture: Bool = false

    var sanitizedItems: [String] {
        let clipped = Array(items.prefix(G2DisplayLimits.maxListItems)).map { G2UTF8.fitListItem($0) }
        return clipped.isEmpty ? ["(Empty)"] : clipped
    }

    var layoutSignature: String {
        "L:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height):\(itemWidth):\(isItemSelectBorderEnabled):\(borderWidth):\(borderColor):\(borderRadius):\(paddingLength):\(isEventCapture):\(sanitizedItems.joined(separator: "\u{1F}"))"
    }

    func toWireParameters() -> [String: Any] {
        return [
            "containerId": max(1, id),
            "containerName": G2UTF8.sanitizeContainerName(name),
            "xPosition": max(0, min(G2DisplayLimits.canvasWidth - 1, x)),
            "yPosition": max(0, min(G2DisplayLimits.canvasHeight - 1, y)),
            "width": max(1, min(G2DisplayLimits.canvasWidth - max(0, x), width)),
            "height": max(1, min(G2DisplayLimits.canvasHeight - max(0, y), height)),
            "borderWidth": max(0, min(5, borderWidth)),
            "borderColor": max(0, min(15, borderColor)),
            "borderRadius": max(0, min(10, borderRadius)),
            "paddingLength": max(0, min(32, paddingLength)),
            "isEventCapture": isEventCapture,
            "itemContainer": [
                "itemNames": sanitizedItems,
                "itemWidth": max(0, min(G2DisplayLimits.canvasWidth, itemWidth)),
                "isItemSelectBorderEnabled": isItemSelectBorderEnabled,
            ],
        ]
    }
}

struct G2ImageContainerSpec: Equatable {
    var id: Int
    var name: String
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    var bmp4Data: Data
    /// The untrimmed picture and where its top-left corner sits on the page. Lets a mounted
    /// page keep its box when the new picture would have been trimmed differently.
    var source: Data? = nil
    var sourceX = 0
    var sourceY = 0
    /// Where the picture's lines of words are, for a picture made of words. A card that covers
    /// part of the picture then hides whole lines, never half of one.
    var words: G2ContainerBox? = nil

    /// The Enterprise SDK sends pictures uncompressed, so blank edges cost Bluetooth time.
    /// Sends only `box` (relative to the picture); falls back to the whole picture.
    static func trimmed(
        id: Int, name: String, source: Data, sourceX: Int, sourceY: Int,
        fullWidth: Int, fullHeight: Int,
        box: (x: Int, y: Int, width: Int, height: Int)?
    ) -> G2ImageContainerSpec {
        let full = G2ImageContainerSpec(
            id: id, name: name, x: sourceX, y: sourceY, width: fullWidth, height: fullHeight,
            bmp4Data: source, source: source, sourceX: sourceX, sourceY: sourceY
        )
        return box.flatMap { full.cut(x: sourceX + $0.x, y: sourceY + $0.y, width: $0.width, height: $0.height) } ?? full
    }

    /// The same picture shown through another page box.
    func cut(x: Int, y: Int, width: Int, height: Int) -> G2ImageContainerSpec? {
        guard let source,
              let data = G2BMP4Encoder.crop(source, x: x - sourceX, y: y - sourceY, width: width, height: height) else {
            return nil
        }
        var copy = self
        copy.x = x; copy.y = y; copy.width = width; copy.height = height
        copy.bmp4Data = data
        return copy
    }

    /// What is left of the picture between two page rows when a card covers the rest. `nil` when
    /// that is blank or lower than the 20 rows an image container needs.
    func band(from top: Int, to bottom: Int) -> G2ImageContainerSpec? {
        var whole = self
        if source == nil { whole.source = bmp4Data; whole.sourceX = x; whole.sourceY = y }
        if let words {
            guard let inside = whole.cut(x: words.x, y: words.y, width: words.width, height: words.height) else { return nil }
            whole = inside
        }
        let lit = G2BMP4Encoder.litRows(of: whole.bmp4Data)
        guard lit.count == whole.height else { return nil }
        var first = max(whole.y, top), end = min(whole.y + whole.height, bottom)
        if words != nil {
            while first > whole.y, first < end, lit[first - whole.y - 1], lit[first - whole.y] { first += 1 }
            while end < whole.y + whole.height, end > first, lit[end - whole.y - 1], lit[end - whole.y] { end -= 1 }
        }
        guard end - first >= G2BMP4Encoder.minHeight,
              lit[(first - whole.y)..<(end - whole.y)].contains(true),
              var left = whole.cut(x: whole.x, y: first, width: whole.width, height: end - first) else { return nil }
        left.source = nil
        left.words = nil
        return left
    }

    func covers(_ other: G2ImageContainerSpec) -> Bool {
        x <= other.x && y <= other.y
            && x + width >= other.x + other.width && y + height >= other.y + other.height
    }

    var layoutSignature: String {
        "I:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height)"
    }

    func toWireParameters() -> [String: Any] {
        let clampedW = max(G2BMP4Encoder.minWidth, min(G2BMP4Encoder.maxWidth, width))
        let clampedH = max(G2BMP4Encoder.minHeight, min(G2BMP4Encoder.maxHeight, height))
        let clampedX = max(0, min(G2DisplayLimits.canvasWidth - clampedW, x))
        let clampedY = max(0, min(G2DisplayLimits.canvasHeight - clampedH, y))
        return [
            "containerId": max(1, id),
            "containerName": G2UTF8.sanitizeContainerName(name),
            "xPosition": clampedX,
            "yPosition": clampedY,
            "width": clampedW,
            "height": clampedH,
        ]
    }
}

struct G2MenuSubItemSpec: Equatable {
    var itemId: Int
    var itemName: String

    var signature: String {
        "\(itemId):\(G2UTF8.sanitizeMenuLabel(itemName))"
    }

    func toWireParameters() -> [String: Any] {
        [
            "itemId": max(1, itemId),
            "itemName": G2UTF8.sanitizeMenuLabel(itemName),
        ]
    }
}

struct G2MenuItemSpec: Equatable {
    var itemId: Int
    var itemName: String
    var position: Int = 0
    var checkedIndex: Int = 0
    var subItems: [G2MenuSubItemSpec] = []

    var signature: String {
        let subs = subItems.prefix(G2DisplayLimits.maxMenuSubItems).map(\.signature).joined(separator: ",")
        return "\(itemId):\(G2UTF8.sanitizeMenuLabel(itemName)):\(position):\(checkedIndex):[\(subs)]"
    }

    func toWireParameters() -> [String: Any] {
        let clippedSubs = Array(subItems.prefix(G2DisplayLimits.maxMenuSubItems))
        var dict: [String: Any] = [
            "itemId": max(1, itemId),
            "itemName": G2UTF8.sanitizeMenuLabel(itemName),
        ]
        // The native G2EvenHubCommandTests cover omitted position. Keep JOAT's
        // workaround for reported missing first rows. The firmware cause is unverified.
        if position > 0 {
            dict["position"] = min(10, position)
        }
        if !clippedSubs.isEmpty {
            dict["checkedIndex"] = max(0, min(clippedSubs.count, checkedIndex))
            dict["subItems"] = clippedSubs.map { $0.toWireParameters() }
        }
        return dict
    }
}

/// The pixels one container occupies, used to keep containers from covering each other.
struct G2ContainerBox: Equatable {
    let name: String, x: Int, y: Int, width: Int, height: Int

    init(_ name: String, _ x: Int, _ y: Int, _ width: Int, _ height: Int) {
        self.name = name; self.x = x; self.y = y; self.width = width; self.height = height
    }

    func overlaps(_ other: G2ContainerBox) -> Bool {
        x < other.x + other.width && other.x < x + width
            && y < other.y + other.height && other.y < y + height
    }
}

struct G2PageSpec: Equatable {
    var widgetId: Int = G2DisplayLimits.widgetId
    var textContainers: [G2TextContainerSpec]
    var listContainers: [G2ListContainerSpec]
    var imageContainers: [G2ImageContainerSpec]
    var menuItems: [G2MenuItemSpec]

    init(
        widgetId: Int = G2DisplayLimits.widgetId,
        textContainers: [G2TextContainerSpec] = [],
        listContainers: [G2ListContainerSpec] = [],
        imageContainers: [G2ImageContainerSpec] = [],
        menuItems: [G2MenuItemSpec] = []
    ) {
        self.widgetId = max(1, widgetId)
        self.textContainers = textContainers
        self.listContainers = listContainers
        self.imageContainers = imageContainers
        self.menuItems = menuItems
    }

    /// Returns a firmware-valid page guaranteeing container counts, unique IDs,
    /// bounds <= 576x288, and at most 1 event capture container.
    func validated() -> G2PageSpec {
        var usedIds: Set<Int> = []
        func uniqueId(_ preferred: Int) -> Int {
            var candidate = max(1, preferred)
            while usedIds.contains(candidate) {
                candidate += 1
            }
            usedIds.insert(candidate)
            return candidate
        }

        var hasEventCapture = false
        var remainingBudget = G2DisplayLimits.maxContainers

        var validTexts: [G2TextContainerSpec] = []
        for var t in textContainers.prefix(G2DisplayLimits.maxTextContainers) where remainingBudget > 0 {
            t.id = uniqueId(t.id)
            t.name = G2UTF8.sanitizeContainerName(t.name, fallback: "t\(t.id)")
            t.x = max(0, min(G2DisplayLimits.canvasWidth - 1, t.x))
            t.y = max(0, min(G2DisplayLimits.canvasHeight - 1, t.y))
            t.width = max(1, min(G2DisplayLimits.canvasWidth - t.x, t.width))
            t.height = max(1, min(G2DisplayLimits.canvasHeight - t.y, t.height))
            if t.isEventCapture {
                if hasEventCapture { t.isEventCapture = false }
                else { hasEventCapture = true }
            }
            validTexts.append(t)
            remainingBudget -= 1
        }

        var validLists: [G2ListContainerSpec] = []
        for var l in listContainers.prefix(G2DisplayLimits.maxListContainers) where remainingBudget > 0 {
            l.id = uniqueId(l.id)
            l.name = G2UTF8.sanitizeContainerName(l.name, fallback: "l\(l.id)")
            l.x = max(0, min(G2DisplayLimits.canvasWidth - 1, l.x))
            l.y = max(0, min(G2DisplayLimits.canvasHeight - 1, l.y))
            l.width = max(1, min(G2DisplayLimits.canvasWidth - l.x, l.width))
            l.height = max(1, min(G2DisplayLimits.canvasHeight - l.y, l.height))
            l.itemWidth = max(0, min(l.width, l.itemWidth))
            l.items = l.sanitizedItems
            if l.isEventCapture {
                if hasEventCapture { l.isEventCapture = false }
                else { hasEventCapture = true }
            }
            validLists.append(l)
            remainingBudget -= 1
        }

        var validImages: [G2ImageContainerSpec] = []
        for var img in imageContainers.prefix(G2DisplayLimits.maxImageContainers) where remainingBudget > 0 {
            img.id = uniqueId(img.id)
            img.name = G2UTF8.sanitizeContainerName(img.name, fallback: "i\(img.id)")
            img.width = max(G2BMP4Encoder.minWidth, min(G2BMP4Encoder.maxWidth, img.width))
            img.height = max(G2BMP4Encoder.minHeight, min(G2BMP4Encoder.maxHeight, img.height))
            img.x = max(0, min(G2DisplayLimits.canvasWidth - img.width, img.x))
            img.y = max(0, min(G2DisplayLimits.canvasHeight - img.height, img.y))
            validImages.append(img)
            remainingBudget -= 1
        }

        if validTexts.isEmpty && validLists.isEmpty && validImages.isEmpty {
            validTexts.append(G2TextContainerSpec(
                id: 1, name: "main", x: 0, y: 0,
                width: G2DisplayLimits.canvasWidth, height: G2DisplayLimits.canvasHeight,
                content: "JOAT", isEventCapture: true
            ))
        }

        var usedMenuIds: Set<Int> = []
        var validMenu: [G2MenuItemSpec] = []
        for var item in menuItems.prefix(G2DisplayLimits.maxMenuItems) {
            var mid = max(1, item.itemId)
            while usedMenuIds.contains(mid) { mid += 1 }
            usedMenuIds.insert(mid)
            item.itemId = mid
            item.itemName = G2UTF8.sanitizeMenuLabel(item.itemName)
            // Keep `position = 0` (omitted on wire) for every menu item so G2 firmware
            // displays the full array in order without ever dropping slot 0.
            item.position = 0
            var usedSubIds: Set<Int> = []
            var validSubs: [G2MenuSubItemSpec] = []
            for var sub in item.subItems.prefix(G2DisplayLimits.maxMenuSubItems) {
                var sid = max(1, sub.itemId)
                while usedSubIds.contains(sid) { sid += 1 }
                usedSubIds.insert(sid)
                sub.itemId = sid
                sub.itemName = G2UTF8.sanitizeMenuLabel(sub.itemName)
                validSubs.append(sub)
            }
            item.subItems = validSubs
            item.checkedIndex = max(0, min(validSubs.count, item.checkedIndex))
            validMenu.append(item)
        }

        // Even's Enterprise guide describes containers side by side on one page and says nothing
        // about stacking them, so no JOAT page has two containers that share pixels. The layouts
        // guarantee it; this only names the layout at fault in the log if one ever breaks the rule.
        var boxes: [G2ContainerBox] = []
        for t in validTexts { boxes.append(G2ContainerBox(t.name, t.x, t.y, t.width, t.height)) }
        for l in validLists { boxes.append(G2ContainerBox(l.name, l.x, l.y, l.width, l.height)) }
        for i in validImages { boxes.append(G2ContainerBox(i.name, i.x, i.y, i.width, i.height)) }
        for (index, box) in boxes.enumerated() {
            for other in boxes.dropFirst(index + 1) where box.overlaps(other) {
                Log.recordMetric("g2 PAGE LAYOUT ERROR \(box.name) covers \(other.name)")
            }
        }

        return G2PageSpec(
            widgetId: widgetId,
            textContainers: validTexts,
            listContainers: validLists,
            imageContainers: validImages,
            menuItems: validMenu
        )
    }

    var layoutSignature: String {
        let t = textContainers.map(\.layoutSignature).joined(separator: "|")
        let l = listContainers.map(\.layoutSignature).joined(separator: "|")
        let i = imageContainers.map(\.layoutSignature).joined(separator: "|")
        let m = menuItems.map(\.signature).joined(separator: "|")
        return "\(widgetId)#T[\(t)]#L[\(l)]#I[\(i)]#M[\(m)]"
    }

    func toWireParameters(includeWidgetId: Bool) -> [String: Any] {
        var params: [String: Any] = [
            "textObjects": textContainers.map { $0.toWireParameters() },
            "listObjects": listContainers.map { $0.toWireParameters() },
            "imageObjects": imageContainers.map { $0.toWireParameters() },
        ]
        if includeWidgetId {
            params["widgetId"] = widgetId
        }
        if !menuItems.isEmpty {
            params["menu"] = [
                "items": menuItems.map { $0.toWireParameters() }
            ]
        }
        return params
    }
}

// MARK: - Workspace Presenter (Smart Diffing + Transparent-Modal Snapshot Stack)

@MainActor
final class GlassWorkspacePresenter {
    private let scheduler: G2CommandScheduler
    private(set) var activeSpec: G2PageSpec?
    private(set) var modalActive = false

    private var savedWorkspaceSpec: G2PageSpec?
    private var lastTextById: [Int: String] = [:]
    private var lastColorById: [Int: Int?] = [:]
    private var lastImageById: [Int: Data] = [:]

    private var retriedImageEpoch: UInt64?
    var canRetryVisibleImages: () -> Bool = { true }

    init(scheduler: G2CommandScheduler) {
        self.scheduler = scheduler
        scheduler.onImagePauseExhausted = { [weak self] epoch in
            self?.retryMissingImagesOnce(epoch: epoch)
        }
    }

    // Static pages have no next animation frame to repair a missing picture.
    // Re-evaluate the current tiles once, never replay a saved page or wake G2.
    private func retryMissingImagesOnce(epoch: UInt64) {
        guard scheduler.pageEpoch == epoch, retriedImageEpoch != epoch else { return }
        retriedImageEpoch = epoch
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.scheduler.pageEpoch == epoch,
                  self.scheduler.isPageActive, self.scheduler.hasPageLease,
                  !self.scheduler.pageTransitionPending, !self.scheduler.closedByWearer,
                  self.canRetryVisibleImages(), let current = self.activeSpec,
                  current.imageContainers.contains(where: {
                      !$0.bmp4Data.isEmpty && self.lastImageById[$0.id] == nil
                  }) else { return }
            self.commitToGlass(current)
        }
    }

    func reset() {
        activeSpec = nil
        savedWorkspaceSpec = nil
        modalActive = false
        lastTextById.removeAll()
        lastColorById.removeAll()
        lastImageById.removeAll()
    }

    /// Presents `spec` cleanly. If `modalActive == true`, updates the saved
    /// underlying workspace without clobbering the foreground modal on the lens.
    func present(_ rawSpec: G2PageSpec) {
        let spec = rawSpec.validated()
        if modalActive {
            savedWorkspaceSpec = spec
            return
        }
        commitToGlass(spec)
    }

    func pushModal(_ rawModalSpec: G2PageSpec) {
        let modalSpec = rawModalSpec.validated()
        if !modalActive {
            savedWorkspaceSpec = activeSpec
            modalActive = true
        }
        commitToGlass(modalSpec)
    }

    func popModal(restore: Bool = true, fallbackSpec: G2PageSpec? = nil) {
        guard modalActive else { return }
        modalActive = false
        let saved = savedWorkspaceSpec ?? fallbackSpec?.validated()
        savedWorkspaceSpec = nil
        if restore, let saved {
            commitToGlass(saved)
        }
    }

    /// Keeps the picture boxes already on the glasses when only their trimming changed. A new
    /// box means a page rebuild, which flickers, resends every picture and loses the wearer's
    /// place in a list or article.
    private func keepingMountedImageBoxes(_ spec: G2PageSpec) -> G2PageSpec {
        guard let current = activeSpec, scheduler.hasPageLease,
              current.imageContainers.count == spec.imageContainers.count else { return spec }
        var adjusted = spec
        for (i, mounted) in current.imageContainers.enumerated() {
            let next = spec.imageContainers[i]
            guard next.id == mounted.id, next.layoutSignature != mounted.layoutSignature else { continue }
            // A chip that appears mid-page waits for the next page: the mounted box still shows
            // the mic, and the chips lie wholly outside it.
            guard mounted.covers(next) || next.name == "hdr-right",
                  let kept = next.cut(x: mounted.x, y: mounted.y, width: mounted.width, height: mounted.height) else {
                return spec
            }
            adjusted.imageContainers[i] = kept
        }
        return adjusted.layoutSignature == current.layoutSignature ? adjusted : spec
    }

    /// An animation frame can only edit the mounted text. It must never recreate
    /// the page, retry a header image or interrupt audio.
    func animateThinkingRow() {
        guard scheduler.isPageActive, !scheduler.hasPendingWork, !modalActive,
              var spec = activeSpec,
              let i = spec.textContainers.firstIndex(where: { $0.name == "conversation" }) else { return }
        var lines = spec.textContainers[i].content.components(separatedBy: "\n")
        let a = GlassTemplates.thinkingRow(alternate: false)
        let b = GlassTemplates.thinkingRow(alternate: true)
        guard let row = lines.lastIndex(where: { $0 == a || $0 == b }) else { return }
        lines[row] = lines[row] == a ? b : a
        spec.textContainers[i].content = lines.joined(separator: "\n")
        activeSpec = spec
        commitText(spec.textContainers[i])
    }

    // Keep the resting pane in activeSpec so a modal or reconnect never saves
    // a tap as inbox content. The existing text queue coalesces repeated swipes.
    func showEmptyInboxFeedback(_ gesture: String?) {
        guard scheduler.isPageActive, !scheduler.closedByWearer,
              !scheduler.pageTransitionPending, !modalActive,
              var pane = activeSpec?.textContainers.first(where: {
                  $0.name == "pane" && $0.content == GlassTemplates.emptyInboxText
              }) else { return }
        if let gesture {
            pane.content = G2FirmwareText.fitOneLine("\(gesture) · Inbox empty", maxWidth: pane.width - 4)
        }
        commitText(pane)
    }

    private func commitText(_ t: G2TextContainerSpec) {
        let bounded = G2UTF8.fitTail(t.content, maxBytes: G2DisplayLimits.maxUpdateTextBytes)
        let prev = lastTextById[t.id]
        let prevColor = lastColorById[t.id] ?? nil
        if prev != bounded || prevColor != t.textColor {
            lastTextById[t.id] = bounded
            lastColorById[t.id] = t.textColor
            let textEpoch = scheduler.pageEpoch
            let expectedText = bounded
            let expectedColor = t.textColor
            scheduler.enqueueTextUpdate(
                containerId: t.id,
                containerName: t.name,
                content: expectedText,
                textColor: expectedColor
            ) { [weak self] result in
                guard let self, case .failure = result else { return }
                if self.scheduler.pageEpoch == textEpoch, self.lastTextById[t.id] == expectedText,
                   (self.lastColorById[t.id] ?? nil) == expectedColor {
                    self.lastTextById.removeValue(forKey: t.id)
                    self.lastColorById.removeValue(forKey: t.id)
                }
            }
        }
    }

    private func commitToGlass(_ requested: G2PageSpec) {
        // After Close JOAT on the glasses, nothing the app pushes on its own may open a page.
        // `EnterpriseGlassesLink.recreateCurrentSurface()` lifts this on a wake, a firmware start or the phone.
        if scheduler.needsPageCreation && scheduler.closedByWearer { return }
        let spec = keepingMountedImageBoxes(requested)
        if let current = activeSpec,
           scheduler.hasPageLease,
           current.layoutSignature == spec.layoutSignature {
            for t in spec.textContainers {
                commitText(t)
            }
            let orderedIncremental = spec.imageContainers
                .filter { !$0.bmp4Data.isEmpty }
                .sorted { a, b in
                    let pa = G2CommandScheduler.imageUploadPriority(containerId: a.id)
                    let pb = G2CommandScheduler.imageUploadPriority(containerId: b.id)
                    return pa != pb ? pa < pb : a.id < b.id
                }
            for img in orderedIncremental {
                if lastImageById[img.id] != img.bmp4Data {
                    let expectedData = img.bmp4Data
                    let imageEpoch = scheduler.pageEpoch
                    lastImageById[img.id] = expectedData
                    scheduler.enqueueImageUpdate(
                        containerId: img.id,
                        containerName: img.name,
                        bmp4Data: expectedData
                    ) { [weak self] result in
                        guard let self, case .failure = result else { return }
                        if self.scheduler.pageEpoch == imageEpoch, self.lastImageById[img.id] == expectedData {
                            self.lastImageById.removeValue(forKey: img.id)
                        }
                    }
                }
            }
            activeSpec = spec
            return
        }

        let useCreate = scheduler.needsPageCreation || activeSpec == nil
        let cmdName = useCreate ? "createPage" : "rebuildPage"
        activeSpec = spec
        lastTextById.removeAll()
        lastColorById.removeAll()
        lastImageById.removeAll()

        for t in spec.textContainers {
            let initial = G2UTF8.fit(t.content, maxBytes: G2DisplayLimits.maxCreateTextBytes)
            lastTextById[t.id] = initial
            lastColorById[t.id] = t.textColor
        }

        scheduler.enqueuePage(
            name: cmdName,
            parameters: spec.toWireParameters(includeWidgetId: useCreate),
            completion: { [weak self] result in
                guard let self, case .failure = result else { return }
                // If this page failed to mount on firmware, invalidate cached state
                // if no newer spec has superseded it so the next commit retries cleanly.
                if self.activeSpec == spec {
                    self.activeSpec = nil
                    self.lastTextById.removeAll()
                    self.lastColorById.removeAll()
                    self.lastImageById.removeAll()
                }
            }
        )

        guard activeSpec == spec else { return }

        // If any text container exceeds create/rebuild's 999 B initial cap,
        // push the full up-to-1,999 B text immediately via updateText.
        for t in spec.textContainers where t.content.utf8.count > G2DisplayLimits.maxCreateTextBytes {
            commitText(t)
        }

        let orderedImages = spec.imageContainers
            .filter { !$0.bmp4Data.isEmpty }
            .sorted { a, b in
                let pa = G2CommandScheduler.imageUploadPriority(containerId: a.id)
                let pb = G2CommandScheduler.imageUploadPriority(containerId: b.id)
                return pa != pb ? pa < pb : a.id < b.id
            }
        for img in orderedImages {
            let expectedData = img.bmp4Data
            let imageEpoch = scheduler.pageEpoch
            lastImageById[img.id] = expectedData
            scheduler.enqueueImageUpdate(
                containerId: img.id,
                containerName: img.name,
                bmp4Data: expectedData
            ) { [weak self] result in
                guard let self, case .failure = result else { return }
                if self.scheduler.pageEpoch == imageEpoch, self.lastImageById[img.id] == expectedData {
                    self.lastImageById.removeValue(forKey: img.id)
                }
            }
        }
    }
}

// MARK: - Even G2 Firmware Text Measurement & Overlay Cutting (1:1 FirmwareText.ts / NotificationCard.ts / ConversationOverlay.ts)

enum G2FirmwareText {
    static let lineHeight = 27
    static let listRowHeight = 40
    static let overlayGap = 6
    static let dimUnderCard = 1
    static let pictureUnderCard = 0.45

    /// Exact Even G2 LVGL glyph pixel advances for ASCII 32...126 exported from `@evenrealities/pretext`.
    private static let asciiWidths: [Int] = [
        5, 4, 6, 15, 13, 14, 16, 4, 7, 7, 8, 10, 5, 10, 5, 8,
        12, 8, 12, 12, 13, 12, 12, 13, 12, 12, 4, 5, 10, 10, 10, 12,
        17, 14, 12, 12, 12, 11, 11, 12, 12, 6, 9, 12, 10, 16, 12, 12,
        12, 12, 12, 12, 12, 12, 14, 16, 14, 14, 13, 7, 8, 7, 10, 9,
        4, 12, 11, 11, 11, 11, 10, 11, 11, 4, 7, 10, 4, 16, 11, 11,
        11, 11, 8, 11, 8, 12, 12, 16, 12, 12, 10, 9, 4, 9, 16,
    ]

    /// Deduplicated LVGL ASCII kerning classes (50 left x 53 right, 0 mismatches across all 9,025 ASCII pairs vs `@evenrealities/pretext`).
    private static let kernLeftClass: [Int] = [
        0,1,2,3,4,5,6,2,7,8,5,5,1,5,1,9,8,10,11,8,12,13,8,14,8,8,15,1,5,5,5,16,
        17,18,19,20,8,21,22,23,10,24,13,25,26,10,10,8,27,8,11,28,29,13,14,30,7,31,7,7,18,10,5,1,
        32,33,34,35,10,36,37,38,39,40,40,41,10,42,39,34,34,43,44,45,46,47,48,48,49,48,3,7,10,5,5,
    ]
    private static let kernRightClass: [Int] = [
        0,1,2,3,4,5,6,2,7,8,9,9,10,9,10,11,7,12,13,14,15,16,7,17,7,7,18,19,20,9,21,22,
        23,24,25,7,25,25,25,7,25,26,27,25,25,25,25,7,25,7,25,28,29,16,30,31,32,33,32,25,34,8,35,36,
        37,38,25,39,39,39,40,41,25,42,43,25,25,44,44,39,45,39,44,46,47,48,49,49,50,51,50,52,25,8,9,
    ]
    private static let kernRightCount = 53
    private static let kernGridBytes: [UInt8] = Array((
        "4444444544443454534444444543433543344444344345344344444444444444434444344443444444334433444443442444343434" +
        "4443444434433344444444343442434433444444444144344333434334333334323333244333333323123322344333341333333333" +
        "4443343434433343434444434444444444344444444444444444444434444344333444344443434424334333444444441443443334" +
        "3433433333432333324433333332312332234433334133323333334334333334333323344232334323333333344332341332232323" +
        "4443444434433343434344443433423433344434344144334333433424323333133313333333214313333333334222231332232223" +
        "5443444444433443434444443443433443444434344144334333444334334334333434344333334323234333344333341443343333" +
        "3433433333432333324433433333322232234433234133334333344434444344333434344444434434334333444343441443343334" +
        "3342432333313331333333321331333333333422223133223222344444444444434444344444444444334433444443442444343434" +
        "4333434433323342434343442442423433333434334244444334444434444344323434244443434333223312434343341443343334" +
        "4433433333431332314433233333311231134433233133323232344434444344333434344444434333234333444343441443343334" +
        "4433433333433333334433333333323333334433333133333333334334333334323323333333333323333333344232341333232323" +
        "2332422332213331332222321331333333322412223023222222244434444344333434344443434334233333444343441443343334" +
        "3443443334433333434444433433333433344433234144334333434334333334333323344232334323333323344332341332232323" +
        "3413423231431322314413133332211231114423133133222131143324333333233314333333324313234333434233331333333333" +
        "4443443434433343434444433433323333344433344244334333433314322333122213333332213302233333334122231221221113" +
        "4443443434423342434444432442333433344433334143334333433304313333123313333233113313333333334112230221222223" +
        "4444444444444444444444444444444444444444444444444444434334333334313233244332333322123312344332330333232323" +
        "4443444434432343424444343433322331243433334144334333444434433344323334244443333333223312444332331333333334" +
        "4443443434432343424444333433322331244433334144334333433324323332123313322332213303333333324121230221222223" +
        "4443444434432343424444343433422433244434344344334333444434444344323434244443434433224322444333442443343334" +
        "4444444444433444434444443443433443344434345244434343434334333334323333244333333323123322344333341333333323" +
        "4443444434432343424444343443322431244433344244334333444434444444324434244443434334224432444343443443343334" +
        "2333433323212231323233321321312321232422223033223232344334333334313333244333333333123312344332341333333333" +
        "3433433333432333323433333333322332234423333133323333334334333334323333244333333323123312344332331333232323" +
        "4332433323323332323333332331312322233423333033333333334334333334323333244333333333123322344333341333333333"
    ).utf8)

    static func scalarWidth(_ scalar: Unicode.Scalar, next: Unicode.Scalar? = nil) -> Int {
        let v = scalar.value
        if v >= 32 && v <= 126 {
            let base = asciiWidths[Int(v - 32)]
            if let nv = next?.value, nv >= 32 && nv <= 126 {
                let lc = kernLeftClass[Int(v - 32)]
                let rc = kernRightClass[Int(nv - 32)]
                let delta = Int(kernGridBytes[lc * kernRightCount + rc]) - 48 - 4
                return base + delta
            }
            return base
        }
        switch v {
        case 163: return 14          // £
        case 169: return 18          // ©
        case 174: return 13          // ®
        case 176: return 8           // °
        case 177, 215, 247: return 10 // ± × ÷
        case 182: return 16          // ¶
        case 183: return 5           // ·
        case 192...198, 200...220: return 14 // Latin-1 accented uppercase
        case 224...255: return 12    // Latin-1 accented lowercase
        case 8211, 8212: return 15   // – —
        case 8216, 8217: return 5    // ‘ ’
        case 8220, 8221: return 8    // “ ”
        case 8230: return 10         // …
        case 8240: return 17         // ‰
        case 8364: return 16         // €
        case 8482: return 14         // ™
        case 8592, 8594: return 17   // ← →
        case 8593, 8595: return 14   // ↑ ↓
        case 8734: return 18         // ∞
        case 9208, 10003: return 4   // ⏸ ✓
        case 9472...9599, 9632...9740: return 20 // box drawing & geometric symbols (■ □ ● ○ ━ ─ │ ▼ ▲ ◆ ★)
        default:
            if (v >= 0x2E80 && v <= 0x9FFF) || (v >= 0xF900 && v <= 0xFAFF) || (v >= 0xAC00 && v <= 0xD7AF) {
                return 20 // CJK
            }
            return 14
        }
    }

    static func width(_ text: String) -> Int {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return 0 }
        var total = 0
        for i in 0..<scalars.count {
            let next: Unicode.Scalar? = (i + 1 < scalars.count) ? scalars[i + 1] : nil
            total += scalarWidth(scalars[i], next: next)
        }
        return total
    }

    /// Exact port of `HudPageBuilder.fitListRow`: flattens whitespace/newlines to single spaces,
    /// truncates to measured pixel width `maxWidth`, AND guarantees `utf8.count <= 63` even after `…`.
    static func fitListRow(_ raw: String, maxWidth: Int) -> String {
        let flat = raw.replacingOccurrences(of: "\0", with: "")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !flat.isEmpty else { return "(Empty)" }
        var budget = G2DisplayLimits.maxListItemBytes
        var fitted = fitOneLine(G2UTF8.fit(flat, maxBytes: budget, ellipsis: ""), maxWidth: maxWidth)
        while fitted.utf8.count > G2DisplayLimits.maxListItemBytes && budget > 4 {
            budget -= 1
            fitted = fitOneLine(G2UTF8.fit(flat, maxBytes: budget, ellipsis: ""), maxWidth: maxWidth)
        }
        if fitted.utf8.count > G2DisplayLimits.maxListItemBytes {
            fitted = G2UTF8.fit(fitted, maxBytes: G2DisplayLimits.maxListItemBytes)
        }
        return fitted.isEmpty ? "(Empty)" : fitted
    }

    static func wrapWords(_ text: String, maxWidth: Int) -> [String] {
        let limit = max(20, maxWidth)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return [" "] }
        // Tokenize preserving exact interior space runs so multi-space separators
        // (`[Claude]  Codex`, `TAP · confirm   2X TAP · cancel`) match LVGL / pretext wrapping 1:1.
        var tokens: [(gap: String, word: String)] = []
        var idx = normalized.startIndex
        while idx < normalized.endIndex {
            var gapStart = idx
            while idx < normalized.endIndex && normalized[idx] == " " {
                idx = normalized.index(after: idx)
            }
            let gap = String(normalized[gapStart..<idx])
            gapStart = idx
            while idx < normalized.endIndex && normalized[idx] != " " {
                idx = normalized.index(after: idx)
            }
            let word = String(normalized[gapStart..<idx])
            if !word.isEmpty {
                tokens.append((gap: tokens.isEmpty ? "" : (gap.isEmpty ? " " : gap), word: word))
            }
        }
        guard !tokens.isEmpty else { return [" "] }
        var lines: [String] = []
        var current = ""
        for token in tokens {
            let candidate = current.isEmpty ? token.word : "\(current)\(token.gap)\(token.word)"
            if width(candidate) <= limit {
                current = candidate
                continue
            }
            if !current.isEmpty {
                lines.append(current)
                current = ""
            }
            if width(token.word) <= limit {
                current = token.word
                continue
            }
            // Split unbroken long token at glyph boundary
            var piece = ""
            for ch in token.word {
                let next = piece + String(ch)
                if !piece.isEmpty && width(next) > limit {
                    lines.append(piece)
                    piece = String(ch)
                } else {
                    piece = next
                }
            }
            current = piece
        }
        if !current.isEmpty { lines.append(current) }
        return lines.isEmpty ? [" "] : lines
    }

    static func wrapParagraphs(_ text: String, maxWidth: Int) -> [String] {
        let rawParas = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        for p in rawParas {
            let trimmed = p.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                out.append(" ")
            } else {
                out.append(contentsOf: wrapWords(trimmed, maxWidth: maxWidth))
            }
        }
        return out.isEmpty ? [" "] : out
    }

    static func fitOneLine(_ text: String, maxWidth: Int) -> String {
        let compact = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if compact.isEmpty || width(compact) <= maxWidth { return compact }
        let chars = Array(compact)
        var lo = 0
        var hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            let candidate = String(chars.prefix(mid)).trimmingCharacters(in: .whitespaces) + "…"
            if width(candidate) <= maxWidth {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let clean = String(chars.prefix(lo)).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? "…" : "\(clean)…"
    }

    static func fitLines(_ text: String, maxWidth: Int, maxLines: Int) -> String {
        let cap = max(1, maxLines)
        let lines = wrapParagraphs(text, maxWidth: maxWidth)
        if lines.count <= cap { return lines.joined(separator: "\n") }
        var kept = Array(lines.prefix(cap))
        let tail = ([kept[cap - 1]] + lines.dropFirst(cap)).joined(separator: " ")
        kept[cap - 1] = fitOneLine(tail, maxWidth: maxWidth)
        return kept.joined(separator: "\n")
    }

    /// Exact port of `FirmwareText.ts:100-116` (`fitLines`): preserves paragraph text unwrapped
    /// so LVGL performs its own native word-wrapping (`diffPx == 0`), appending `"…"` only when
    /// the paragraph exceeds `maxLines` firmware lines.
    static func fitLinesUnwrapped(_ text: String, maxWidth: Int, maxLines: Int) -> String {
        let cap = max(1, maxLines)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
        guard !normalized.isEmpty else { return " " }
        if wrapParagraphs(normalized, maxWidth: maxWidth).count <= cap {
            return normalized
        }
        let words = normalized.split(whereSeparator: { $0 == " " }).map(String.init)
        var lo = 0
        var hi = words.count
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            let candidate = words.prefix(mid).joined(separator: " ").trimmingCharacters(in: .newlines) + "…"
            if wrapParagraphs(candidate, maxWidth: maxWidth).count <= cap {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        if lo > 0 {
            return words.prefix(lo).joined(separator: " ").trimmingCharacters(in: .newlines) + "…"
        }
        return fitOneLine(normalized, maxWidth: maxWidth)
    }

    /// Spaces required to advance just past `label` so bright/wrapped text aligns cleanly.
    static func labelPad(_ label: String) -> String {
        let space = 5
        let nameW = width(label)
        var count = Int((Double(width("\(label) ")) / Double(space)).rounded())
        while count * space < nameW + 2 { count += 1 }
        return String(repeating: " ", count: max(1, count))
    }

    static func labelGapSpaces(_ label: String) -> Int {
        let space = 5
        let padW = width(labelPad(label))
        return max(1, Int((Double(padW - width(label)) / Double(space)).rounded()))
    }

    /// Hanging indent for `"Sender: message"` paragraphs (`FirmwareText.ts:264-282`).
    static func hangingLines(_ paragraph: String, maxWidth: Int) -> [String] {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [" "] }
        if let colon = trimmed.firstIndex(of: ":"),
           colon > trimmed.startIndex,
           trimmed.distance(from: trimmed.startIndex, to: colon) <= 32 {
            let speaker = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let rest = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !speaker.isEmpty && !rest.isEmpty {
                let label = "\(speaker):"
                let pad = labelPad(label)
                let indent = width(pad)
                if maxWidth - indent >= maxWidth / 2 {
                    let rows = wrapWords(rest, maxWidth: maxWidth - indent)
                    let gap = String(repeating: " ", count: labelGapSpaces(label))
                    return rows.enumerated().map { idx, row in
                        idx == 0 ? "\(label)\(gap)\(row)" : "\(pad)\(row)"
                    }
                }
            }
        }
        return wrapWords(trimmed, maxWidth: maxWidth)
    }

    static func centered(_ text: String, width: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return " " }
        let room = max(0, width - self.width(trimmed))
        let spaces = max(0, (room / 5) / 2)
        return String(repeating: " ", count: spaces) + trimmed
    }

    static func rightAligned(_ text: String, width: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return " " }
        let fitted = fitOneLine(trimmed, maxWidth: width)
        let room = max(0, width - self.width(fitted))
        let spaces = max(0, room / 5)
        return String(repeating: " ", count: spaces) + fitted
    }

    /// Exact 1:1 port of `GesturePolicy.formatHint` (`GesturePolicy.ts:62-88`):
    /// normalizes legacy Mac wording (`left x2`, `hold`, `double-click`, `long-press`,
    /// `up previous · down more`) into the canonical `tap · swipe · long tap · 2x tap` order.
    static func formatHint(_ hint: String) -> String {
        func replace(_ s: String, _ pattern: String, _ template: String, caseInsensitive: Bool = true) -> String {
            var opts: String.CompareOptions = [.regularExpression]
            if caseInsensitive { opts.insert(.caseInsensitive) }
            return s.replacingOccurrences(of: pattern, with: template, options: opts)
        }
        var words = hint
        words = replace(words, #"\bBack:\s*(?:double[- ]?(?:click|tap)|left\s*(?:x|×)\s*2)\s+to\s+([^·]+?)\s*(?=·|$)"#, "2x tap: $1")
        words = replace(words, #"\bBack:\s*(?:double[- ]?(?:click|tap)|left\s*(?:x|×)\s*2)"#, "2x tap: back")
        words = replace(words, #"left\s*(?:x|×)\s*2\s+(?=[A-Z])"#, "2x tap: ", caseInsensitive: false)
        words = replace(words, #"left\s*(?:x|×)\s*2"#, "2x tap")
        words = replace(words, #"(?<![\w-])(?:x|×)\s*2(?![\w])"#, "2x tap")
        words = replace(words, #"double[- ]?(?:click|tap)"#, "2x tap")
        words = replace(words, #"long[- ]?press"#, "long tap")
        words = replace(words, #"\bhold\b"#, "long tap")
        words = replace(words, #"\bup previous\s*·\s*down more\b"#, "swipe: page")
        words = replace(words, #"\bdown more\b"#, "swipe: more")
        words = replace(words, #"\bup previous\b"#, "swipe: previous")
        words = replace(words, #"\bdown older\b"#, "swipe: older")

        let order = ["tap", "swipe", "long tap", "2x tap"]
        let segments = words
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return "" }
        func rank(_ seg: String) -> Int {
            let lower = seg.lowercased()
            for (idx, key) in order.enumerated() {
                if lower == key || lower.hasPrefix(key + ":") || lower.hasPrefix(key + " ") {
                    return idx
                }
            }
            return -1
        }
        let gestures = segments.enumerated()
            .filter { rank($0.element) >= 0 }
            .sorted { a, b in
                let ra = rank(a.element), rb = rank(b.element)
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
        var next = 0
        let out = segments.map { seg -> String in
            if rank(seg) >= 0 {
                defer { next += 1 }
                return gestures[next]
            }
            return seg
        }
        return out.joined(separator: " · ")
    }

    /// Joins Mac's 62-column reader slices back into clean paragraphs (`EvenFont.ts` `readerParagraphs`).
    static func readerParagraphs(_ items: [String]) -> [String] {
        var out: [String] = []
        for raw in items {
            for line in raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n") {
                out.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        return out
    }

    /// Lays out paragraphs into single firmware lines (`FirmwareText.ts` `layoutLines`).
    static func layoutLines(_ text: String, maxWidth: Int) -> [String] {
        let rawParas = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        for p in rawParas {
            let trimmed = p.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                out.append("")
            } else {
                out.append(contentsOf: wrapWords(trimmed, maxWidth: maxWidth))
            }
        }
        return out.isEmpty ? [""] : out
    }

    /// Lays out Messages/Mail conversations with hanging speaker indents (`FirmwareText.ts` `layoutHanging`).
    static func layoutHanging(_ text: String, maxWidth: Int) -> [String] {
        let rawParas = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        for p in rawParas {
            let trimmed = p.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                out.append("")
            } else {
                out.append(contentsOf: hangingLines(trimmed, maxWidth: maxWidth))
            }
        }
        return out.isEmpty ? [""] : out
    }

    /// Paginates measured firmware lines into `lineCapacity`-line pages within `maxBytes` (`FirmwareText.ts`).
    static func paginateLines(_ lines: [String], lineCapacity: Int, maxBytes: Int = G2DisplayLimits.maxCreateTextBytes) -> [String] {
        let cap = max(1, lineCapacity)
        var pages: [String] = []
        var cur: [String] = []
        var bytes = 0
        for line in lines {
            let clean = line.isEmpty ? "" : line
            let addBytes = clean.utf8.count + (cur.isEmpty ? 0 : 1)
            if !cur.isEmpty && (cur.count >= cap || bytes + addBytes > maxBytes) {
                pages.append(cur.joined(separator: "\n"))
                cur = []
                bytes = 0
            }
            cur.append(clean)
            bytes += clean.utf8.count + (cur.count > 1 ? 1 : 0)
        }
        if !cur.isEmpty {
            pages.append(cur.joined(separator: "\n"))
        }
        return pages.isEmpty ? [" "] : pages
    }

    /// Seven-line views of a scrolling reader. Each swipe moves seven lines, and the last view is
    /// the last seven lines.
    static func scrollViews(_ lines: [String], visibleLines: Int = 7) -> [String] {
        let lastStart = max(0, lines.count - visibleLines)
        return stride(from: 0, to: max(1, lines.count), by: visibleLines).map { line in
            let start = min(line, lastStart)
            let view = lines[start..<min(lines.count, start + visibleLines)].joined(separator: "\n")
            return view.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? " " : view
        }
    }

    static func paginateMeasured(_ text: String, maxWidth: Int, lineCapacity: Int) -> [String] {
        paginateLines(layoutLines(text, maxWidth: maxWidth), lineCapacity: lineCapacity)
    }

    /// Paginates from the newest end (`QUICKNOTES · NEW NOTE`, `FirmwareText.ts` `paginateFromEnd`),
    /// so the newest words fill the last page cleanly without leaving orphan lines.
    static func paginateFromEnd(_ text: String, maxWidth: Int, lineCapacity: Int) -> [String] {
        let all = layoutLines(text, maxWidth: maxWidth)
        let cap = max(1, lineCapacity)
        guard all.count > cap else {
            return paginateLines(all, lineCapacity: cap)
        }
        var chunks: [[String]] = []
        var idx = all.count
        while idx > 0 {
            let start = max(0, idx - cap)
            var slice = Array(all[start..<idx])
            while slice.joined(separator: "\n").utf8.count > G2DisplayLimits.maxCreateTextBytes && slice.count > 1 {
                slice.removeFirst()
            }
            chunks.append(slice)
            idx -= slice.count
        }
        return chunks.reversed().map { $0.joined(separator: "\n") }
    }

    static func progressBar(fraction: Double, width: Int) -> String {
        let unit = max(1, self.width("━"), self.width("─"))
        let cells = max(1, width / unit)
        let clamped = max(0.0, min(1.0, fraction))
        let filled = Int((clamped * Double(cells)).rounded())
        return String(repeating: "━", count: filled) + String(repeating: "─", count: max(0, cells - filled))
    }

    static func containerLineCapacity(height: Int, padding: Int, border: Int = 0) -> Int {
        max(0, (height - 2 * (padding + border)) / lineHeight)
    }

    /// Cuts a text container to end ABOVE `limit` (`ConversationOverlay.ts:40-59`).
    /// Preserves row boundaries for columnar/multi-row containers (`pane-l`, `pane`, `nav-lbl`,
    /// `nav-val`, `tk-*`) so rows never merge onto the last visible line.
    static func cutTextAbove(_ spec: G2TextContainerSpec, limit: Int) -> G2TextContainerSpec? {
        let room = min(spec.height, limit - spec.y)
        guard room > 0 else { return nil }
        let drawsText = !spec.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let lines = containerLineCapacity(height: room, padding: spec.paddingLength, border: spec.borderWidth)
        if drawsText && lines < 1 { return nil }
        if !drawsText && room < 2 * spec.borderWidth + 2 { return nil }
        let innerW = max(16, spec.width - 2 * (spec.paddingLength + spec.borderWidth))
        let fitted: String
        if !drawsText {
            fitted = spec.content
        } else {
            let columnarNames: Set<String> = ["pane-l", "pane", "nav-lbl", "nav-val", "tk-top", "tk-clock", "tk-foot"]
            if columnarNames.contains(spec.name) || spec.content.contains("\n") {
                let rawLines = spec.content
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .components(separatedBy: "\n")
                var keptLines: [String] = []
                for row in rawLines {
                    if keptLines.count >= lines { break }
                    let trimmed = row.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        keptLines.append(" ")
                    } else if width(row) <= innerW {
                        // Preserve intentional leading indentation (e.g. hanging indents on
                        // `MESSAGES · CONVERSATION` / `MAIL · MESSAGE` speaker continuation rows).
                        keptLines.append(row)
                    } else {
                        let wrapped = wrapWords(trimmed, maxWidth: innerW)
                        for wLine in wrapped {
                            if keptLines.count >= lines { break }
                            keptLines.append(wLine)
                        }
                    }
                }
                if !keptLines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                    return nil
                }
                fitted = keptLines.joined(separator: "\n")
            } else {
                fitted = fitLines(spec.content, maxWidth: innerW, maxLines: lines)
            }
        }
        var copy = spec
        copy.height = room
        copy.content = fitted
        copy.isEventCapture = false
        return copy
    }

    /// Cuts a list container to end ABOVE `limit` (`ConversationOverlay.ts:61-66`),
    /// slicing `items` to the exact count of whole 40px rows that fit so LVGL never
    /// renders a vertically half-sliced row right above the floating card's top border.
    static func cutListAbove(_ spec: G2ListContainerSpec, limit: Int) -> G2ListContainerSpec? {
        let room = min(spec.height, limit - spec.y)
        let pad = spec.paddingLength
        let usable = room - 2 * pad
        guard usable >= listRowHeight else { return nil }
        let wholeRows = usable / listRowHeight
        let visibleItems = Array(spec.sanitizedItems.prefix(wholeRows))
        guard !visibleItems.isEmpty else { return nil }
        let snappedHeight = min(room, visibleItems.count * listRowHeight + 2 * pad)
        var copy = spec
        copy.height = snappedHeight
        copy.items = visibleItems
        copy.isEventCapture = false
        copy.isItemSelectBorderEnabled = false
        return copy
    }

    /// Cuts a text container to start BELOW `limit` and dims it (`NotificationCard.ts:171-197`).
    static func cutTextBelow(_ spec: G2TextContainerSpec, limit: Int) -> G2TextContainerSpec? {
        guard !spec.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if spec.y >= limit {
            var copy = spec
            copy.isEventCapture = false
            copy.textColor = min(spec.textColor ?? dimUnderCard, dimUnderCard)
            return copy
        }
        let inset = spec.paddingLength + spec.borderWidth
        // Without a border only the words must clear the card; an outline must clear it whole.
        let top = spec.borderWidth > 0 ? spec.y : spec.y + inset
        let hidden = Int(ceil(Double(limit - top) / Double(lineHeight)))
        let newY = spec.y + hidden * lineHeight
        let newH = spec.height - hidden * lineHeight
        guard hidden > 0, newH >= lineHeight + 2 * inset else { return nil }
        let innerW = max(16, spec.width - 2 * inset)
        // The rows of the overview are one line each, and the app names keep their indent beside ">".
        let allLines = spec.name == "pane-l"
            ? spec.content.components(separatedBy: "\n")
            : wrapParagraphs(spec.content, maxWidth: innerW)
        guard hidden < allLines.count else { return nil }
        let remaining = Array(allLines.dropFirst(hidden))
        guard remaining.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let visibleCap = max(1, (newH - 2 * inset) / lineHeight)
        let kept = Array(remaining.prefix(visibleCap)).joined(separator: "\n")
        var copy = spec
        copy.y = newY
        copy.height = newH
        copy.content = kept
        copy.isEventCapture = false
        copy.textColor = min(spec.textColor ?? dimUnderCard, dimUnderCard)
        return copy
    }

    /// Cuts a list container to start BELOW `limit` (`NotificationCard.ts:200-218`).
    static func cutListBelow(_ spec: G2ListContainerSpec, limit: Int) -> G2ListContainerSpec? {
        let hidden = spec.y >= limit ? 0 : Int(ceil(Double(limit - (spec.y + spec.paddingLength)) / Double(listRowHeight)))
        let rest = Array(spec.sanitizedItems.dropFirst(max(0, hidden)))
        let newH = spec.height - max(0, hidden) * listRowHeight
        guard !rest.isEmpty, newH >= listRowHeight + 2 * spec.paddingLength else { return nil }
        var copy = spec
        copy.y = spec.y + max(0, hidden) * listRowHeight
        copy.height = newH
        copy.items = rest
        copy.isEventCapture = false
        copy.isItemSelectBorderEnabled = false
        return copy
    }
}

// MARK: - Shared containers (every JOAT screen is built from these)

extension G2TextContainerSpec {
    /// Words inside a border.
    static func card(
        id: Int, name: String, x: Int, y: Int, width: Int, height: Int,
        _ content: String, color: Int = 4, border: Int = 1, borderColor: Int = 6,
        padding: Int = 4, radius: Int = 4, takesInput: Bool = false
    ) -> G2TextContainerSpec {
        G2TextContainerSpec(
            id: id, name: name, x: x, y: y, width: width, height: height,
            content: content, textColor: color,
            borderWidth: border, borderColor: borderColor, borderRadius: radius,
            paddingLength: padding, isEventCapture: takesInput
        )
    }

    /// Height of a card that shows `lines` whole lines of text.
    static func cardHeight(lines: Int, border: Int = 1, padding: Int = 4) -> Int {
        lines * G2FirmwareText.lineHeight + 2 * (border + padding)
    }

    /// Lines of dim and bright words, one container per line. A text container has a single
    /// `textColor`, so a line keeps its own brightness only in its own container.
    static func lines(
        firstId: Int, name: String, x: Int, y: Int, width: Int,
        dim: String, bright: String, count: Int, takesInput: Bool = false
    ) -> [G2TextContainerSpec] {
        let dimRows = dim.components(separatedBy: "\n"), brightRows = bright.components(separatedBy: "\n")
        return (0..<count).map { row in
            let quiet = row < dimRows.count ? dimRows[row] : "", loud = row < brightRows.count ? brightRows[row] : ""
            let isBright = !loud.trimmingCharacters(in: .whitespaces).isEmpty
            return G2TextContainerSpec(
                id: firstId + row, name: "\(name)-\(row + 1)",
                x: x, y: y + row * G2FirmwareText.lineHeight, width: width, height: G2FirmwareText.lineHeight,
                content: G2FirmwareText.fitRow(isBright ? loud : quiet, maxWidth: width), textColor: isBright ? 4 : 2,
                isEventCapture: takesInput && row == 0
            )
        }
    }

    /// An outline around other containers, drawn as four thin lines so it never lies under them.
    static func outline(firstId: Int, name: String, x: Int, y: Int, width: Int, height: Int) -> [G2TextContainerSpec] {
        [
            (x, y, width, 2), (x, y + height - 2, width, 2),
            (x, y + 2, 2, height - 4), (x + width - 2, y + 2, 2, height - 4),
        ].enumerated().map { side, line in
            G2TextContainerSpec(
                id: firstId + side, name: "\(name)-\(side + 1)", x: line.0, y: line.1, width: line.2, height: line.3,
                content: " ", textColor: 1, borderWidth: 1, borderColor: 6
            )
        }
    }

    /// The gesture line along the bottom of a page.
    static func hint(_ hint: String, x: Int = 0, width: Int = G2DisplayLimits.canvasWidth) -> G2TextContainerSpec {
        G2TextContainerSpec(
            id: 4, name: "hint", x: x, y: 253, width: width, height: 35,
            content: G2FirmwareText.fitOneLine(G2FirmwareText.formatHint(hint), maxWidth: width - 8),
            textColor: 1, paddingLength: 4
        )
    }
}

extension G2ListContainerSpec {
    /// The selectable list: the full page, or the right half beside a card or picture.
    static func rows(_ items: [String], rightHalf: Bool = false, selectable: Bool = true) -> G2ListContainerSpec {
        G2ListContainerSpec(
            id: 6, name: "list", x: rightHalf ? 288 : 0, y: 35, width: rightHalf ? 288 : 576, height: 216,
            items: items.prefix(G2DisplayLimits.maxListItems).map {
                G2FirmwareText.fitListRow($0, maxWidth: rightHalf ? 236 : 524)
            },
            itemWidth: rightHalf ? 272 : 0, isItemSelectBorderEnabled: selectable,
            paddingLength: 8, isEventCapture: true
        )
    }
}

extension G2FirmwareText {
    /// One line without trailing spaces, cut to `maxWidth`.
    static func fitRow(_ raw: String, maxWidth: Int) -> String {
        let end = raw.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        if end.trimmingCharacters(in: .whitespaces).isEmpty { return " " }
        return width(end) <= maxWidth ? end : fitOneLine(end, maxWidth: maxWidth)
    }
}

/// Something running now, shown as a tile on the overview.
struct G2RunningWork: Equatable {
    var name: String
    var value: String
    /// How far along it is, for things that have an end.
    var fraction: Double? = nil
}

struct G2OverviewRow: Equatable {
    var app: String
    var sender: String
    var body: String
}

// MARK: - JOAT's screens

enum GlassTemplates {
    /// The header as two pictures, trimmed to what is drawn. Boxes follow the page name and the
    /// presence of chips, never the clock, so a minute tick cannot change the layout.
    static func spineImages(left: Data, right: Data) -> [G2ImageContainerSpec] {
        [
            .trimmed(
                id: 17, name: "hdr-left", source: left, sourceX: 0, sourceY: 0, fullWidth: 288, fullHeight: 24,
                box: headerLeftBox(left)
            ),
            .trimmed(
                id: 18, name: "hdr-right", source: right, sourceX: 288, sourceY: 0, fullWidth: 288, fullHeight: 24,
                box: headerRightBox(right)
            ),
        ]
    }

    /// Reserve both fields even when no activity is running. Only their contents
    /// change, so the page lease, custom title, mic and body artwork can stay put.
    static func withLiveHeader(_ page: G2PageSpec, clock: String, activities: [String]) -> G2PageSpec {
        let texts = page.textContainers, lists = page.listContainers, images = page.imageContainers
        let ids = texts.map(\.id) + lists.map(\.id) + images.map(\.id)
        guard texts.count + 2 <= G2DisplayLimits.maxTextContainers,
              ids.count + 2 <= G2DisplayLimits.maxContainers,
              !ids.contains(91), !ids.contains(92),
              texts.allSatisfy({ $0.y >= 27 }), lists.allSatisfy({ $0.y >= 27 }),
              let l = images.firstIndex(where: { $0.id == 17 && $0.name == "hdr-left" }),
              let r = images.firstIndex(where: { $0.id == 18 && $0.name == "hdr-right" }),
              images[r].x + images[r].width == 504,
              let title = images[l].cut(x: 88, y: 0, width: max(24, images[l].x + images[l].width - 88), height: 24),
              let mic = images[r].cut(x: 480, y: 0, width: 24, height: 24) else { return page }

        var output = page
        output.imageContainers[l] = title
        output.imageContainers[r] = mic
        output.textContainers.append(G2TextContainerSpec(
            id: 91, name: "hdr-clock", x: 24, y: 0, width: 64, height: 27,
            content: clock, textColor: 3
        ))
        output.textContainers.append(G2TextContainerSpec(
            id: 92, name: "hdr-activity", x: 296, y: 0, width: 180, height: 27,
            content: activityText(activities), textColor: 3
        ))
        return output
    }

    static func activityText(_ activities: [String]) -> String {
        let fitted = G2FirmwareText.fitOneLine(activities.joined(separator: " · "), maxWidth: 180)
        return fitted.isEmpty ? " " : fitted
    }

    /// Starts just left of the clock (x 30) and ends after the page name, in 16 px steps.
    private static func headerLeftBox(_ bmp: Data) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard let ink = G2BMP4Encoder.inkBounds(of: bmp), ink.minX >= 24 else { return nil }
        let width = max(64, (ink.maxX + 1 - 24 + 15) / 16 * 16)
        return 24 + width <= 288 ? (24, 0, width, 24) : nil
    }

    /// The mic always sits in 192..<216. Chips end before it and widen the box in 32 px steps;
    /// a battery after it keeps the full right side.
    private static func headerRightBox(_ bmp: Data) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard let ink = G2BMP4Encoder.inkBounds(of: bmp) else { return nil }
        let start = ink.minX >= 192 ? 192 : ink.minX / 32 * 32
        let end = ink.maxX < 216 ? 216 : 288
        return (start, 0, end - start, 24)
    }

    /// How many notifications the overview lists at once.
    static func overviewRowCount(hasRunning: Bool) -> Int { hasRunning ? 3 : 7 }

    static let emptyInboxText = "No new notifications"

    /// 1. JOAT overview: time, date, weather and Mac status on the first line, a tile for each
    /// running thing, then the new notifications one line each.
    /// - The list keeps its height for any number of notifications, so moving the ">", turning to
    ///   the next few and a new arrival only send text (`updateText`).
    /// - Only a different number of tiles, or a list that becomes empty, changes the layout.
    static func joatHomeOverview(
        time: String,
        day: String,
        micPicture: Data,
        running: [G2RunningWork] = [],
        notifications: [G2OverviewRow] = [],
        marked: Int = 0,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        let left = 20, right = 556
        var texts = [
            G2TextContainerSpec(
                id: 3, name: "time", x: left, y: 4, width: 92, height: 31,
                content: time, textColor: 4, paddingLength: 2
            ),
            G2TextContainerSpec(
                id: 2, name: "info", x: 114, y: 4, width: 426, height: 31,
                content: G2FirmwareText.fitOneLine(day, maxWidth: 422), textColor: 3, paddingLength: 2
            ),
        ]

        let tiles = runningTiles(running)
        if !tiles.isEmpty {
            let gap = 10
            let width = (right - left - gap * (tiles.count - 1)) / tiles.count
            let inner = width - 18
            for (i, tile) in tiles.enumerated() {
                var lines = [G2FirmwareText.fitOneLine(tile.name, maxWidth: inner)]
                if let fraction = tile.fraction {
                    lines.append(G2FirmwareText.fitOneLine(tile.value, maxWidth: inner))
                    lines.append(G2FirmwareText.progressBar(fraction: fraction, width: inner))
                } else {
                    lines.append(G2FirmwareText.fitLines(tile.value, maxWidth: inner, maxLines: 2))
                }
                texts.append(.card(
                    id: 12 + i, name: "run-\(i + 1)", x: left + i * (width + gap), y: 44, width: width,
                    height: G2TextContainerSpec.cardHeight(lines: 3, padding: 8),
                    lines.joined(separator: "\n"), padding: 8, radius: 8
                ))
            }
        }

        let top = tiles.isEmpty ? 44 : 151
        let hint: String
        if notifications.isEmpty {
            texts.append(G2TextContainerSpec(
                id: 1, name: "pane", x: left, y: top, width: right - left, height: 31,
                content: emptyInboxText, textColor: 3, paddingLength: 2, isEventCapture: true
            ))
            hint = "“JOAT …”"
        } else {
            let perView = overviewRowCount(hasRunning: !tiles.isEmpty)
            let mark = max(0, min(notifications.count - 1, marked))
            let first = mark / perView * perView
            let rows = notifications.enumerated().dropFirst(first).prefix(perView)
            let height = perView * G2FirmwareText.lineHeight + 4
            texts.append(G2TextContainerSpec(
                id: 16, name: "pane-l", x: left, y: top, width: 118, height: height,
                content: rows.map {
                    ($0.offset == mark ? "> " : "   ") + G2FirmwareText.fitOneLine($0.element.app, maxWidth: 98)
                }.joined(separator: "\n"), textColor: 2, paddingLength: 2
            ))
            texts.append(G2TextContainerSpec(
                id: 1, name: "pane", x: 140, y: top, width: 422, height: height,
                content: rows.map {
                    let sender = G2FirmwareText.fitOneLine($0.element.sender, maxWidth: 190)
                    let line = sender.isEmpty ? $0.element.body : "\(sender): \($0.element.body)"
                    return G2FirmwareText.fitOneLine(line, maxWidth: 416)
                }.joined(separator: "\n"), textColor: 4, paddingLength: 2, isEventCapture: true
            ))
            hint = notifications.count == 1
                ? "tap: read"
                : "\(mark + 1) of \(notifications.count) · swipe: move · tap: read · 2x tap: top"
        }
        texts.append(G2TextContainerSpec(
            id: 4, name: "hint", x: 0, y: 257, width: 576, height: 31,
            content: G2FirmwareText.fitOneLine(hint, maxWidth: 572), textColor: 2, paddingLength: 2
        ))

        var pictures: [G2ImageContainerSpec] = []
        let header = G2ImageContainerSpec.trimmed(
            id: 18, name: "hdr-right", source: micPicture, sourceX: 288, sourceY: 0,
            fullWidth: 288, fullHeight: 24, box: (192, 0, 24, 24)
        )
        if header.width == 24 {
            var mic = header
            mic.x = 544
            mic.y = 2
            mic.source = nil
            pictures = [mic]
        }
        return G2PageSpec(textContainers: texts, imageContainers: pictures, menuItems: menuItems)
    }

    /// Three tiles at most. With more running, the third says how many more and names them.
    private static func runningTiles(_ running: [G2RunningWork]) -> [G2RunningWork] {
        guard running.count > 3 else { return running }
        let rest = running.dropFirst(2)
        return running.prefix(2) + [
            G2RunningWork(name: "\(rest.count) more", value: rest.map(\.name).joined(separator: ", ")),
        ]
    }

    private static let conversationTextWidth = 458
    private static let conversationStages = [1, 2, 3, 5, 7]

    /// One turn as finished lines: "You:" or "JOAT:" first, later lines indented under the words.
    private static func conversationRows(role: String, text: String) -> [String] {
        let label = role == "user" ? "You:" : "JOAT:"
        let pad = G2FirmwareText.labelPad(label)
        let first = label + String(repeating: " ", count: G2FirmwareText.labelGapSpaces(label))
        let room = conversationTextWidth - max(G2FirmwareText.width(first), G2FirmwareText.width(pad))
        var rows: [String] = []
        for paragraph in text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n") {
            let clean = paragraph.trimmingCharacters(in: .whitespaces)
            rows.append(contentsOf: clean.isEmpty ? [" "] : G2FirmwareText.wrapWords(clean, maxWidth: room))
        }
        if rows.isEmpty { rows = [" "] }
        return rows.enumerated().map { $0.offset == 0 ? first + $0.element : pad + $0.element }
    }

    static func thinkingRow(alternate: Bool) -> String {
        alternate ? "○ ●" : "● ○"
    }

    static func conversationRows(
        turns: [(role: String, text: String)], state: String, showListeningGlyph: Bool
    ) -> [String] {
        conversationLayout(turns: turns, state: state, showListeningGlyph: showListeningGlyph,
                           minimum: 1, browsing: false).rows
    }

    private static func conversationCapacity(rows: Int, minimum: Int) -> Int {
        let needed = max(max(1, min(7, minimum)), min(7, rows))
        return conversationStages.first { $0 >= needed } ?? 7
    }

    /// How many lines the conversation card shows, so an open conversation keeps its size.
    static func joatAssistantConversationLines(
        turns: [(role: String, text: String)],
        state: String = "ready",
        showListeningGlyph: Bool = false,
        minLineCapacity: Int = 1
    ) -> Int {
        let rows = conversationRows(turns: turns, state: state, showListeningGlyph: showListeningGlyph)
        return conversationCapacity(rows: rows.count, minimum: minLineCapacity)
    }

    /// 2. JOAT conversation: one bordered card holding both speakers and, for `Continue?`, a reply
    /// draft or a running tool, a centred last line. The page it was opened from is cut to end
    /// above the card.
    static func joatAssistantConversation(
        spineLeft: Data,
        spineRight: Data,
        turns: [(role: String, text: String)],
        state: String = "ready",
        showListeningGlyph: Bool = false,
        scrollFromTail: Int? = nil,
        footerText: String? = nil,
        underlay: G2PageSpec? = nil,
        menuItems: [G2MenuItemSpec] = [],
        minLineCapacity: Int = 1
    ) -> G2PageSpec {
        let transcript = conversationLayout(turns: turns, state: state, showListeningGlyph: showListeningGlyph,
                                            minimum: minLineCapacity, browsing: scrollFromTail != nil)
        let capacity = transcript.capacity
        let last = transcript.windows.count - 1
        let index = last - min(last, max(0, scrollFromTail ?? 0))
        let range = transcript.windows[index]
        var visible = Array(transcript.rows[range])
        if last > 0 {
            let earlier = index > 0 ? "Up: earlier" : "Start"
            let newer = index < last ? "Down: newer" : "Latest"
            let position = "\(range.lowerBound+1)-\(range.upperBound)/\(transcript.rows.count)"
            while visible.count < capacity - 1 { visible.append(" ") }
            visible.append(G2FirmwareText.centered("\(earlier)  ·  \(position)  ·  \(newer)", width: 472))
        }
        while visible.count < capacity { visible.append(" ") }

        let footer = footerText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !footer.isEmpty {
            visible.append(G2FirmwareText.centered(G2FirmwareText.fitOneLine(footer, maxWidth: conversationTextWidth), width: 472))
        }
        let cardHeight = G2TextContainerSpec.cardHeight(lines: visible.count, padding: 8)
        let cardTop = 274 - cardHeight
        // One pixel closer than other cards.
        let limit = cardTop - G2FirmwareText.overlayGap + 1
        return pageAroundCard(
            .card(
                id: 11, name: "conversation", x: 36, y: cardTop, width: 504, height: cardHeight,
                visible.joined(separator: "\n"), borderColor: 12, padding: 8, takesInput: true
            ),
            spineLeft: spineLeft, spineRight: spineRight, underlay: underlay,
            cutText: { G2FirmwareText.cutTextAbove($0, limit: limit) },
            cutList: { G2FirmwareText.cutListAbove($0, limit: limit) },
            cutPicture: { $0.band(from: 0, to: limit) },
            menuItems: menuItems
        )
    }

    /// Computes the exact maximum `scrollFromTail` offset for a JOAT conversation box so `scrollUp`
    /// never accumulates unbounded dead swipes beyond the top of the transcript.
    static func joatAssistantConversationMaxScroll(
        turns: [(role: String, text: String)],
        state: String = "ready",
        showListeningGlyph: Bool = false,
        minLineCapacity: Int = 1
    ) -> Int {
        conversationLayout(turns: turns, state: state, showListeningGlyph: showListeningGlyph,
                           minimum: minLineCapacity, browsing: true).windows.count - 1
    }

    /// A swipe moves one line inside a long answer, then crosses to the adjacent
    /// question and answer. A pair of short exchanges still has two positions.
    private static func conversationLayout(
        turns: [(role: String, text: String)], state: String, showListeningGlyph: Bool,
        minimum: Int, browsing: Bool
    ) -> (rows: [String], capacity: Int, windows: [Range<Int>]) {
        var rows: [String] = []
        var starts = [0]
        for turn in turns {
            if browsing, turn.role == "user", !rows.isEmpty { starts.append(rows.count) }
            rows += conversationRows(role: turn.role, text: turn.text)
        }
        let last = turns.last?.role
        if turns.isEmpty { rows = conversationRows(role: "assistant", text: "Ready.") }
        if state != "ready", last == "user" { rows.append(thinkingRow(alternate: false)) }
        if showListeningGlyph, last != "user" { rows += conversationRows(role: "user", text: "■ □") }
        let capacity = conversationCapacity(rows: rows.count, minimum: minimum)
        guard browsing, starts.count > 1 || rows.count > capacity else {
            return (rows, capacity, [max(0, rows.count - capacity)..<rows.count])
        }
        let size = max(1, capacity - 1)
        var windows: [Range<Int>] = []
        for (first, end) in zip(starts, starts.dropFirst() + [rows.count]) {
            for line in first...max(first, end - size) {
                windows.append(line..<min(end, line + size))
            }
        }
        return (rows, capacity, windows)
    }

    /// A card on a page that keeps what fits beside it. The page's own containers are cut to end
    /// before the card or start after it, so nothing lies under the card.
    private static func pageAroundCard(
        _ card: G2TextContainerSpec,
        spineLeft: Data,
        spineRight: Data,
        underlay: G2PageSpec?,
        cutText: (G2TextContainerSpec) -> G2TextContainerSpec?,
        cutList: (G2ListContainerSpec) -> G2ListContainerSpec?,
        cutPicture: (G2ImageContainerSpec) -> G2ImageContainerSpec?,
        menuItems: [G2MenuItemSpec]
    ) -> G2PageSpec {
        let reserved: Set<Int> = [card.id, 17, 18, 91, 92]
        var texts: [G2TextContainerSpec] = []
        var lists: [G2ListContainerSpec] = []
        var pictures: [G2ImageContainerSpec] = []
        if let underlay {
            pictures = Array(underlay.imageContainers.filter { !reserved.contains($0.id) }.compactMap(cutPicture).prefix(2))
            var rest: [(y: Int, text: G2TextContainerSpec?, list: G2ListContainerSpec?)] = []
            // The card draws the header itself, so the overview's own first line makes way for it.
            for t in underlay.textContainers where !reserved.contains(t.id) && t.y >= 24 {
                let draws = !t.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || t.borderWidth > 0
                if draws, let cut = cutText(t) { rest.append((cut.y, cut, nil)) }
            }
            for l in underlay.listContainers where !reserved.contains(l.id) {
                if let cut = cutList(l) { rest.append((cut.y, nil, cut)) }
            }
            rest.sort { $0.y < $1.y }
            for item in rest.prefix(G2DisplayLimits.maxTextContainers - 1) {
                if let t = item.text { texts.append(t) }
                if let l = item.list { lists.append(l) }
            }
        }
        return G2PageSpec(
            textContainers: texts + [card],
            listContainers: lists,
            imageContainers: pictures + spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    /// 3. List page.
    static func joatListPage(
        spineLeft: Data,
        spineRight: Data,
        items: [String],
        hint: String,
        selectable: Bool = true,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        G2PageSpec(
            textContainers: [G2TextContainerSpec.hint(hint)],
            listContainers: [G2ListContainerSpec.rows(items, selectable: selectable)],
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    /// 3b. Agent Terminal picker: status lines on the left, list on the right.
    static func joatTerminalPickerPage(
        spineLeft: Data,
        spineRight: Data,
        dimText: String,
        brightText: String,
        items: [String],
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        func tidy(_ rows: String) -> String {
            rows.components(separatedBy: "\n")
                .map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
                .joined(separator: "\n")
        }
        return G2PageSpec(
            textContainers: G2TextContainerSpec.lines(
                firstId: 36, name: "tp", x: 28, y: 48, width: 240,
                dim: tidy(dimText), bright: tidy(brightText), count: 6
            ) + [.hint(hint)],
            listContainers: [G2ListContainerSpec.rows(items, rightHalf: true)],
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    /// 4. Reminders: next-up picture on the left, list on the right.
    static func joatRemindersSplitPage(
        spineLeft: Data,
        spineRight: Data,
        reminderCardBMP4: Data,
        items: [String],
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        G2PageSpec(
            textContainers: [G2TextContainerSpec.hint(hint)],
            listContainers: [G2ListContainerSpec.rows(items, rightHalf: true)],
            imageContainers: spineImages(left: spineLeft, right: spineRight) + [
                G2ImageContainerSpec(
                    id: 19, name: "rem-card", x: 0, y: 35, width: 288, height: 144, bmp4Data: reminderCardBMP4,
                    words: G2ContainerBox("rem-words", 16, 41, 256, 132) // Inside its outline.
                ),
            ],
            menuItems: menuItems
        )
    }

    /// 5. Pomodoro, timer and stopwatch: mode and status, then the clock and its bar, then
    /// details, one under the other. Only the clock box changes each second.
    static func joatTimekeepingSplitPage(
        spineLeft: Data,
        spineRight: Data,
        dimText: String,
        brightText: String,
        items: [String],
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        let details = dimText.components(separatedBy: "\n")
        func box(_ id: Int, _ name: String, y: Int, _ rows: [String], color: Int) -> G2TextContainerSpec {
            G2TextContainerSpec(
                id: id, name: name, x: 28, y: y, width: 240, height: 2 * G2FirmwareText.lineHeight,
                content: rows.prefix(2).map { G2FirmwareText.fitRow($0, maxWidth: 240) }.joined(separator: "\n"), textColor: color
            )
        }
        return G2PageSpec(
            textContainers: [
                box(26, "tk-top", y: 48, Array(details.prefix(2)), color: 2),
                box(27, "tk-clock", y: 102, brightText.components(separatedBy: "\n"), color: 4),
                box(28, "tk-foot", y: 156, Array(details.dropFirst(4)), color: 2),
                G2TextContainerSpec.hint(hint),
            ] + G2TextContainerSpec.outline(firstId: 40, name: "tk-line", x: 16, y: 40, width: 264, height: 205),
            listContainers: [G2ListContainerSpec.rows(items, rightHalf: true)],
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    /// 6. 16px-inset Reader / QuickNotes / Navigation pre-route text page (`HudPageBuilder.textPageLayout`).
    /// `body` is one page of `G2FirmwareText.paginateLines`: only lines that fit the container.
    static func joatReaderPage(
        spineLeft: Data,
        spineRight: Data,
        body: String,
        cueBand: String? = nil,
        hint: String,
        inset: Bool = true,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        let sideX = inset ? 12 : 0
        let sideW = inset ? 552 : 576
        let cue = cueBand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let mainY = cue.isEmpty ? 35 : 96
        let mainH = cue.isEmpty ? 218 : 155
        var texts: [G2TextContainerSpec] = []
        if !cue.isEmpty {
            texts.append(G2TextContainerSpec.card(
                id: 2, name: "cue", x: sideX, y: 32, width: sideW, height: 60,
                cueBand ?? cue, color: 3, borderColor: 10, radius: 6
            ))
        }
        texts.append(G2TextContainerSpec(
            id: 1, name: "main", x: sideX, y: mainY, width: sideW, height: mainH,
            content: body, textColor: 4, paddingLength: 4, isEventCapture: true
        ))
        texts.append(G2TextContainerSpec.hint(hint, x: sideX, width: sideW))
        return G2PageSpec(
            textContainers: texts,
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    private static let notificationBodyWidth = 464
    private static let notificationBodyLines = 6

    /// The first line of each view of a notification's text. A view that is not the last ends in a
    /// line cut with "…", so the next view starts with that line shown whole.
    static func notificationViewStarts(_ senderAndBody: String) -> [Int] {
        let total = G2FirmwareText.hangingLines(senderAndBody, maxWidth: notificationBodyWidth).count
        let last = max(0, total - notificationBodyLines)
        return Array(stride(from: 0, to: last, by: notificationBodyLines - 1)) + [last]
    }

    /// 7. Notification: one bordered card with the app name and age on its first line and the
    /// message under it. The page it interrupts keeps only what fits below the card, dimmed.
    static func joatNotificationCard(
        spineLeft: Data = Data(),
        spineRight: Data = Data(),
        app: String,
        meta: String,
        senderAndBody: String,
        underlay: G2PageSpec? = nil,
        menuItems: [G2MenuItemSpec] = [],
        minBodyLines: Int = 1,
        firstLine: Int = 0
    ) -> G2PageSpec {
        let bodyWidth = notificationBodyWidth
        let roomLines = notificationBodyLines
        let wrapped = Array(G2FirmwareText.hangingLines(senderAndBody, maxWidth: bodyWidth).dropFirst(firstLine))
        let naturalLines = max(1, min(roomLines, wrapped.count))
        let bodyLines = max(max(1, min(roomLines, minBodyLines)), naturalLines)
        let bodyContent: String = {
            if wrapped.count <= naturalLines {
                return wrapped.joined(separator: "\n")
            }
            var kept = Array(wrapped.prefix(naturalLines))
            let last = kept[naturalLines - 1]
            let leadSpaces = last.prefix(while: { $0 == " " })
            let leadW = G2FirmwareText.width(String(leadSpaces))
            let rest = ([String(last.dropFirst(leadSpaces.count))]
                + wrapped.dropFirst(naturalLines).map { $0.trimmingCharacters(in: .whitespaces) })
                .joined(separator: " ")
            kept[naturalLines - 1] = "\(leadSpaces)\(G2FirmwareText.fitOneLine(rest, maxWidth: max(40, bodyWidth - leadW)))"
            return kept.joined(separator: "\n")
        }()

        let cleanApp = app.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = G2FirmwareText.fitOneLine(cleanApp.isEmpty ? "Notification" : cleanApp, maxWidth: 288)
        let cleanMeta = meta.trimmingCharacters(in: .whitespacesAndNewlines)
        let age = cleanMeta.isEmpty ? "" : G2FirmwareText.rightAligned(cleanMeta, width: bodyWidth - G2FirmwareText.width(head))
        let top = 30
        // The card never follows the text's size while stepping, so that only updates text.
        let height = G2TextContainerSpec.cardHeight(lines: 1 + bodyLines, padding: 8)
        let limit = top + height + G2FirmwareText.overlayGap
        return pageAroundCard(
            .card(
                id: 24, name: "note-body", x: 40, y: top, width: 496, height: height,
                head + age + "\n" + bodyContent, borderColor: 12, padding: 8, takesInput: true
            ),
            spineLeft: spineLeft, spineRight: spineRight, underlay: underlay,
            cutText: { G2FirmwareText.cutTextBelow($0, limit: limit) },
            cutList: { G2FirmwareText.cutListBelow($0, limit: limit) },
            cutPicture: {
                $0.band(from: limit, to: G2DisplayLimits.canvasHeight).map { rest in
                    var dimmed = rest
                    dimmed.bmp4Data = G2BMP4Encoder.dimmed(rest.bmp4Data, factor: G2FirmwareText.pictureUnderCard)
                    return dimmed
                }
            },
            menuItems: menuItems
        )
    }

    /// 8. Dedicated Confirmation Decision Surface (`HudPageBuilder.confirmationLayout`).
    static func joatConfirmationPage(
        spineLeft: Data,
        spineRight: Data,
        title: String,
        question: String,
        choices: String,
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        let fittedTitle = G2FirmwareText.fitOneLine(title, maxWidth: 568)
        let fittedQuestion = G2FirmwareText.fitLinesUnwrapped(
            question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Confirm requested action." : question,
            maxWidth: 568,
            maxLines: 3
        )
        return G2PageSpec(
            textContainers: [
                G2TextContainerSpec(
                    id: 1, name: "main", x: 0, y: 35, width: 576, height: 144,
                    content: "\(fittedTitle)\n\n\(fittedQuestion)", textColor: 4, paddingLength: 4, isEventCapture: true
                ),
                G2TextContainerSpec(
                    id: 2, name: "context", x: 0, y: 183, width: 576, height: 35,
                    content: G2FirmwareText.fitOneLine(choices, maxWidth: 568), textColor: 3, paddingLength: 4
                ),
                G2TextContainerSpec.hint(hint),
            ],
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }

    /// The map's top edge lines up with the turn arrow, and the next direction sits under the
    /// map on the same two text rows as ETA and the progress bar.
    static let navMapBox = (x: 296, y: 38, width: 264, height: 144)
    static let navNextBox = (x: 296, y: 192, width: 264, height: 54)

    /// 9. Active Navigation: turn arrow, current direction, SPD/LEFT/ETA pod, route map, next direction.
    static func joatNavigationActive(
        spineLeft: Data,
        spineRight: Data,
        turnBadgeBMP4: Data,
        schematicBMP4: Data,
        maneuverText: String,
        nextText: String,
        podLabels: String,
        podValues: String,
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        let fittedManeuver = G2FirmwareText.fitLines(maneuverText, maxWidth: 196, maxLines: 3)
        let fittedNext = G2FirmwareText.fitLines(nextText, maxWidth: navNextBox.width, maxLines: 2)
        let fittedPodLabels = podLabels
            .components(separatedBy: "\n")
            .prefix(3)
            .map { $0.isEmpty ? "" : G2FirmwareText.fitOneLine($0, maxWidth: 56) }
            .joined(separator: "\n")
        let fittedPodValues = podValues
            .components(separatedBy: "\n")
            .prefix(4)
            .map { $0.isEmpty ? "" : G2FirmwareText.fitOneLine($0, maxWidth: 188) }
            .joined(separator: "\n")
        return G2PageSpec(
            textContainers: [
                G2TextContainerSpec(
                    id: 1, name: "main", x: 80, y: 35, width: 204, height: 89,
                    content: fittedManeuver, textColor: 4, paddingLength: 4, isEventCapture: true
                ),
                G2TextContainerSpec(
                    id: 27, name: "nav-lbl", x: 26, y: 138, width: 56, height: 81, content: fittedPodLabels, textColor: 2
                ),
                G2TextContainerSpec(
                    id: 28, name: "nav-val", x: 84, y: 138, width: 188, height: 108, content: fittedPodValues, textColor: 4
                ),
                G2TextContainerSpec.hint(hint, x: 12, width: 552),
                G2TextContainerSpec(
                    id: 30, name: "nav-next", x: navNextBox.x, y: navNextBox.y,
                    width: navNextBox.width, height: navNextBox.height, content: fittedNext, textColor: 3
                ),
            ],
            imageContainers: spineImages(left: spineLeft, right: spineRight) + [
                G2ImageContainerSpec(id: 25, name: "nav-turn", x: 16, y: 38, width: 56, height: 56, bmp4Data: turnBadgeBMP4),
                G2ImageContainerSpec(
                    id: 20, name: "nav-map", x: navMapBox.x, y: navMapBox.y,
                    width: navMapBox.width, height: navMapBox.height, bmp4Data: schematicBMP4
                ),
            ],
            menuItems: menuItems
        )
    }

    /// 10. Agent Terminal: agents line, status lines, transcript lines and gesture line. A quiet
    /// status takes one line, a running step two, a question or problem three.
    static func joatAgentTerminalDeck(
        spineLeft: Data,
        spineRight: Data,
        rosterBar: String,
        podDim: String,
        podBright: String,
        podTier: String,
        streamDim: String,
        streamBright: String,
        footer: String,
        menuItems: [G2MenuItemSpec]
    ) -> G2PageSpec {
        let statusLines: Int, bodyLines: Int, bodyY: Int
        switch podTier {
        case "expanded": (statusLines, bodyLines, bodyY) = (3, 3, 154)
        case "working": (statusLines, bodyLines, bodyY) = (2, 4, 125)
        default: (statusLines, bodyLines, bodyY) = (1, 5, 98)
        }
        let roster = G2TextContainerSpec.card(
            id: 8, name: "terminal-roster", x: 12, y: 30, width: 552, height: 29,
            G2FirmwareText.fitOneLine(rosterBar, maxWidth: 540), color: 3, padding: 0
        )
        let foot = G2TextContainerSpec(
            id: 4, name: "terminal-foot", x: 12, y: 258, width: 552, height: 29,
            content: G2FirmwareText.fitOneLine(footer, maxWidth: 548), textColor: 2, paddingLength: 1
        )
        return G2PageSpec(
            textContainers: [roster]
                + G2TextContainerSpec.lines(
                    firstId: 9, name: "terminal-pod", x: 14, y: 63, width: 536,
                    dim: podDim, bright: podBright, count: statusLines
                )
                + G2TextContainerSpec.lines(
                    firstId: 12, name: "terminal-txt", x: 22, y: bodyY, width: 532,
                    dim: streamDim, bright: streamBright, count: bodyLines, takesInput: true
                )
                + [foot],
            imageContainers: spineImages(left: spineLeft, right: spineRight),
            menuItems: menuItems
        )
    }
}

// MARK: - Golden EvenHub Wire Contract Validator

enum G2WireContractValidator {
    private static func isStrictInt(_ value: Any) -> Int? {
        if value is Bool { return nil }
        return value as? Int
    }

    static func verify(command: String, parameters: [String: Any]) -> [String] {
        var errors: [String] = []
        switch command {
        case "createPage", "rebuildPage":
            let allowedTop: Set<String> = command == "createPage"
                ? ["widgetId", "textObjects", "listObjects", "imageObjects", "menu"]
                : ["textObjects", "listObjects", "imageObjects", "menu"]
            for key in parameters.keys where !allowedTop.contains(key) {
                errors.append("\(command): unknown top-level key '\(key)'")
            }
            if command == "createPage", let wid = parameters["widgetId"], isStrictInt(wid) == nil {
                errors.append("createPage: widgetId must be Int")
            }
            let texts = parameters["textObjects"] as? [[String: Any]] ?? []
            let lists = parameters["listObjects"] as? [[String: Any]] ?? []
            let images = parameters["imageObjects"] as? [[String: Any]] ?? []
            if texts.count > G2DisplayLimits.maxTextContainers {
                errors.append("\(command): textObjects count \(texts.count) > 8")
            }
            if lists.count > G2DisplayLimits.maxListContainers {
                errors.append("\(command): listObjects count \(lists.count) > 4")
            }
            if images.count > G2DisplayLimits.maxImageContainers {
                errors.append("\(command): imageObjects count \(images.count) > 4")
            }
            let total = texts.count + lists.count + images.count
            if total == 0 || total > G2DisplayLimits.maxContainers {
                errors.append("\(command): total containers \(total) not in 1...12")
            }

            var usedIds: Set<Int> = []
            var eventCaptureCount = 0

            let textKeys: Set<String> = [
                "containerId", "containerName", "xPosition", "yPosition", "width", "height",
                "borderWidth", "borderColor", "borderRadius", "paddingLength", "content",
                "isEventCapture", "textColor"
            ]
            for (i, t) in texts.enumerated() {
                for key in t.keys where !textKeys.contains(key) {
                    errors.append("\(command).textObjects[\(i)]: unknown key '\(key)'")
                }
                if let cid = t["containerId"].flatMap(isStrictInt) {
                    if !usedIds.insert(cid).inserted { errors.append("\(command): duplicate containerId \(cid)") }
                } else {
                    errors.append("\(command).textObjects[\(i)]: missing Int containerId")
                }
                if let cname = t["containerName"] as? String {
                    if cname.isEmpty || cname.utf8.count > G2DisplayLimits.maxContainerNameBytes {
                        errors.append("\(command).textObjects[\(i)]: containerName not in 1...15B")
                    }
                } else {
                    errors.append("\(command).textObjects[\(i)]: missing String containerName")
                }
                if let content = t["content"] as? String {
                    if content.utf8.count > G2DisplayLimits.maxCreateTextBytes {
                        errors.append("\(command).textObjects[\(i)]: content \(content.utf8.count)B > 999B")
                    }
                } else {
                    errors.append("\(command).textObjects[\(i)]: missing String content")
                }
                if let cap = t["isEventCapture"] as? Bool {
                    if cap { eventCaptureCount += 1 }
                } else {
                    errors.append("\(command).textObjects[\(i)]: isEventCapture must be Bool")
                }
            }

            let listKeys: Set<String> = [
                "containerId", "containerName", "xPosition", "yPosition", "width", "height",
                "borderWidth", "borderColor", "borderRadius", "paddingLength",
                "isEventCapture", "itemContainer"
            ]
            let itemContainerKeys: Set<String> = ["itemNames", "itemWidth", "isItemSelectBorderEnabled"]
            for (i, l) in lists.enumerated() {
                for key in l.keys where !listKeys.contains(key) {
                    errors.append("\(command).listObjects[\(i)]: unknown key '\(key)'")
                }
                if let cid = l["containerId"].flatMap(isStrictInt) {
                    if !usedIds.insert(cid).inserted { errors.append("\(command): duplicate containerId \(cid)") }
                } else {
                    errors.append("\(command).listObjects[\(i)]: missing Int containerId")
                }
                if let cname = l["containerName"] as? String {
                    if cname.isEmpty || cname.utf8.count > G2DisplayLimits.maxContainerNameBytes {
                        errors.append("\(command).listObjects[\(i)]: containerName not in 1...15B")
                    }
                } else {
                    errors.append("\(command).listObjects[\(i)]: missing String containerName")
                }
                if let cap = l["isEventCapture"] as? Bool {
                    if cap { eventCaptureCount += 1 }
                } else {
                    errors.append("\(command).listObjects[\(i)]: isEventCapture must be Bool")
                }
                if let ic = l["itemContainer"] as? [String: Any] {
                    for key in ic.keys where !itemContainerKeys.contains(key) {
                        errors.append("\(command).listObjects[\(i)].itemContainer: unknown key '\(key)'")
                    }
                    if let names = ic["itemNames"] as? [String] {
                        if names.count > G2DisplayLimits.maxListItems {
                            errors.append("\(command).listObjects[\(i)]: itemNames count \(names.count) > 20")
                        }
                        for (j, item) in names.enumerated() where item.utf8.count > G2DisplayLimits.maxListItemBytes {
                            errors.append("\(command).listObjects[\(i)].itemNames[\(j)] > 63B")
                        }
                    } else {
                        errors.append("\(command).listObjects[\(i)].itemContainer: missing [String] itemNames")
                    }
                    if !(ic["isItemSelectBorderEnabled"] is Bool) {
                        errors.append("\(command).listObjects[\(i)].itemContainer: isItemSelectBorderEnabled must be Bool")
                    }
                } else {
                    errors.append("\(command).listObjects[\(i)]: missing itemContainer")
                }
            }

            let imageKeys: Set<String> = [
                "containerId", "containerName", "xPosition", "yPosition", "width", "height"
            ]
            for (i, img) in images.enumerated() {
                for key in img.keys where !imageKeys.contains(key) {
                    errors.append("\(command).imageObjects[\(i)]: unknown key '\(key)'")
                }
                if let cid = img["containerId"].flatMap(isStrictInt) {
                    if !usedIds.insert(cid).inserted { errors.append("\(command): duplicate containerId \(cid)") }
                } else {
                    errors.append("\(command).imageObjects[\(i)]: missing Int containerId")
                }
                if let cname = img["containerName"] as? String {
                    if cname.isEmpty || cname.utf8.count > G2DisplayLimits.maxContainerNameBytes {
                        errors.append("\(command).imageObjects[\(i)]: containerName not in 1...15B")
                    }
                } else {
                    errors.append("\(command).imageObjects[\(i)]: missing String containerName")
                }
                if let w = img["width"].flatMap(isStrictInt), let h = img["height"].flatMap(isStrictInt) {
                    if !(G2BMP4Encoder.minWidth...G2BMP4Encoder.maxWidth).contains(w) ||
                        !(G2BMP4Encoder.minHeight...G2BMP4Encoder.maxHeight).contains(h) {
                        errors.append("\(command).imageObjects[\(i)]: dimensions \(w)x\(h) out of bounds")
                    }
                } else {
                    errors.append("\(command).imageObjects[\(i)]: width/height must be Int")
                }
            }

            if eventCaptureCount > 1 {
                errors.append("\(command): \(eventCaptureCount) containers have isEventCapture == true (max 1)")
            }

            if let menu = parameters["menu"] as? [String: Any] {
                for key in menu.keys where key != "items" {
                    errors.append("\(command).menu: unknown key '\(key)'")
                }
                let items = menu["items"] as? [[String: Any]] ?? []
                if items.isEmpty || items.count > G2DisplayLimits.maxMenuItems {
                    errors.append("\(command).menu.items count \(items.count) not in 1...10")
                }
                let mKeys: Set<String> = ["itemId", "itemName", "position", "checkedIndex", "subItems"]
                let sKeys: Set<String> = ["itemId", "itemName"]
                let positions = items.map { $0["position"].flatMap(isStrictInt) ?? 0 }
                if positions.contains(0) && positions.contains(where: { $0 > 0 }) {
                    errors.append("\(command).menu.items: mixed position 0 and >0 drops item 0 on G2 firmware")
                }
                for (mi, m) in items.enumerated() {
                    for key in m.keys where !mKeys.contains(key) {
                        errors.append("\(command).menu.items[\(mi)]: unknown key '\(key)'")
                    }
                    if let label = m["itemName"] as? String, label.utf8.count > G2DisplayLimits.maxMenuLabelBytes {
                        errors.append("\(command).menu.items[\(mi)].itemName > 31B")
                    }
                    let subs = m["subItems"] as? [[String: Any]] ?? []
                    if subs.count > G2DisplayLimits.maxMenuSubItems {
                        errors.append("\(command).menu.items[\(mi)].subItems count > 5")
                    }
                    for (si, s) in subs.enumerated() {
                        for key in s.keys where !sKeys.contains(key) {
                            errors.append("\(command).menu.items[\(mi)].subItems[\(si)]: unknown key '\(key)'")
                        }
                        if let sl = s["itemName"] as? String, sl.utf8.count > G2DisplayLimits.maxMenuLabelBytes {
                            errors.append("\(command).menu.items[\(mi)].subItems[\(si)].itemName > 31B")
                        }
                    }
                }
            }

        case "updateText":
            let allowed: Set<String> = ["containerId", "containerName", "contentOffset", "contentLength", "content", "textColor"]
            for key in parameters.keys where !allowed.contains(key) {
                errors.append("updateText: unknown key '\(key)'")
            }
            guard let content = parameters["content"] as? String else {
                errors.append("updateText: missing String content")
                return errors
            }
            if content.utf8.count > G2DisplayLimits.maxUpdateTextBytes {
                errors.append("updateText: content \(content.utf8.count)B > 1999B")
            }
            if let len = parameters["contentLength"].flatMap(isStrictInt), len != content.utf8.count {
                errors.append("updateText: contentLength \(len) != utf8.count \(content.utf8.count)")
            }

        case "updateImage":
            let allowed: Set<String> = ["containerId", "containerName", "data", "compressMode"]
            for key in parameters.keys where !allowed.contains(key) {
                errors.append("updateImage: unknown key '\(key)'")
            }
            guard let data = parameters["data"] as? Data else {
                errors.append("updateImage: missing Data")
                return errors
            }
            let mode = parameters["compressMode"].flatMap(isStrictInt) ?? 0
            guard (0...2).contains(mode) else {
                errors.append("updateImage: compressMode \(mode) out of range 0...2")
                return errors
            }
            if mode == 0 {
                if data.count <= G2BMP4Encoder.headerByteCount ||
                    data[0] != 0x42 || data[1] != 0x4D || data[10] != 118 || data[28] != 4 {
                    errors.append("updateImage: invalid BMP4 header")
                }
            } else if data.isEmpty || data.count > 1_048_576 {
                errors.append("updateImage: compressed payload size \(data.count) invalid")
            }

        case "audioControl":
            if !(parameters["enabled"] is Bool) || Set(parameters.keys) != Set(["enabled"]) {
                errors.append("audioControl: expected exact {enabled: Bool}")
            }

        case "imuControl":
            let allowed: Set<String> = ["enabled", "reportFrequency"]
            for key in parameters.keys where !allowed.contains(key) {
                errors.append("imuControl: unknown key '\(key)'")
            }
            if !(parameters["enabled"] is Bool) {
                errors.append("imuControl: enabled must be Bool")
            }
            if let rawFreq = parameters["reportFrequency"] {
                if let freq = isStrictInt(rawFreq) {
                    if !(100...1000).contains(freq) {
                        errors.append("imuControl: reportFrequency \(freq) not in 100...1000")
                    }
                } else {
                    errors.append("imuControl: reportFrequency must be Int")
                }
            }

        case "menuSubitemResponse":
            let allowed: Set<String> = ["parentItemId", "subItemId", "status"]
            for key in parameters.keys where !allowed.contains(key) {
                errors.append("menuSubitemResponse: unknown key '\(key)'")
            }
            if let pid = parameters["parentItemId"].flatMap(isStrictInt), pid >= 1 {} else {
                errors.append("menuSubitemResponse: parentItemId must be Int >= 1")
            }
            if let sid = parameters["subItemId"].flatMap(isStrictInt), sid >= 1 {} else {
                errors.append("menuSubitemResponse: subItemId must be Int >= 1")
            }
            if let rawStatus = parameters["status"], isStrictInt(rawStatus) == nil {
                errors.append("menuSubitemResponse: status must be Int")
            }

        case "menuStartupFailed":
            let allowed: Set<String> = ["errorCode", "errorString"]
            for key in parameters.keys where !allowed.contains(key) {
                errors.append("menuStartupFailed: unknown key '\(key)'")
            }
            if let code = parameters["errorCode"].flatMap(isStrictInt), code >= 0 {} else {
                errors.append("menuStartupFailed: errorCode must be Int >= 0")
            }
            if let rawMsg = parameters["errorString"] {
                if let msg = rawMsg as? String {
                    if msg.utf8.count > 199 || msg.utf8.contains(0) {
                        errors.append("menuStartupFailed: errorString exceeds 199B or contains NUL")
                    }
                } else {
                    errors.append("menuStartupFailed: errorString must be String")
                }
            }

        case "shutdownPage":
            if let mode = parameters["exitMode"].flatMap(isStrictInt),
               (0...1).contains(mode),
               Set(parameters.keys) == Set(["exitMode"]) {} else {
                errors.append("shutdownPage: expected exact {exitMode: 0...1}")
            }

        default:
            errors.append("Unknown EvenHub command '\(command)'")
        }
        return errors
    }
}
