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
    var zOrderIndex: Int? = nil

    var layoutSignature: String {
        "T:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height):\(borderWidth):\(borderColor):\(borderRadius):\(paddingLength):\(isEventCapture):\(zOrderIndex ?? -1)"
    }

    func toWireParameters() -> [String: Any] {
        var dict: [String: Any] = [
            "containerId": max(1, id),
            "containerName": G2UTF8.sanitizeContainerName(name),
            "xPosition": max(0, min(G2DisplayLimits.canvasWidth - 1, x)),
            "yPosition": max(0, min(G2DisplayLimits.canvasHeight - 1, y)),
            "width": max(1, min(G2DisplayLimits.canvasWidth - max(0, x), width)),
            "height": max(1, min(G2DisplayLimits.canvasHeight - max(0, y), height)),
            "content": G2UTF8.fit(content, maxBytes: G2DisplayLimits.maxCreateTextBytes),
            "borderWidth": max(0, min(5, borderWidth)),
            "borderColor": max(0, min(15, borderColor)),
            "borderRadius": max(0, min(10, borderRadius)),
            "paddingLength": max(0, min(32, paddingLength)),
            "isEventCapture": isEventCapture,
        ]
        if let textColor {
            dict["textColor"] = max(0, min(4, textColor))
        }
        if let zOrderIndex {
            dict["zOrderIndex"] = max(0, zOrderIndex)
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
    var zOrderIndex: Int? = nil

    var sanitizedItems: [String] {
        let clipped = Array(items.prefix(G2DisplayLimits.maxListItems)).map { G2UTF8.fitListItem($0) }
        return clipped.isEmpty ? ["(Empty)"] : clipped
    }

    var layoutSignature: String {
        "L:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height):\(itemWidth):\(isItemSelectBorderEnabled):\(borderWidth):\(borderColor):\(borderRadius):\(paddingLength):\(isEventCapture):\(zOrderIndex ?? -1):\(sanitizedItems.joined(separator: "\u{1F}"))"
    }

    func toWireParameters() -> [String: Any] {
        var dict: [String: Any] = [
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
        if let zOrderIndex {
            dict["zOrderIndex"] = max(0, zOrderIndex)
        }
        return dict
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
    var zOrderIndex: Int? = nil

    var layoutSignature: String {
        "I:\(id):\(G2UTF8.sanitizeContainerName(name)):\(x):\(y):\(width):\(height):\(zOrderIndex ?? -1)"
    }

    func toWireParameters() -> [String: Any] {
        let clampedW = max(G2BMP4Encoder.minWidth, min(G2BMP4Encoder.maxWidth, width))
        let clampedH = max(G2BMP4Encoder.minHeight, min(G2BMP4Encoder.maxHeight, height))
        let clampedX = max(0, min(G2DisplayLimits.canvasWidth - clampedW, x))
        let clampedY = max(0, min(G2DisplayLimits.canvasHeight - clampedH, y))
        var dict: [String: Any] = [
            "containerId": max(1, id),
            "containerName": G2UTF8.sanitizeContainerName(name),
            "xPosition": clampedX,
            "yPosition": clampedY,
            "width": clampedW,
            "height": clampedH,
        ]
        if let zOrderIndex {
            dict["zOrderIndex"] = max(0, zOrderIndex)
        }
        return dict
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
        return [
            "itemId": max(1, itemId),
            "itemName": G2UTF8.sanitizeMenuLabel(itemName),
            "position": max(0, min(10, position)),
            "checkedIndex": max(0, min(clippedSubs.count, checkedIndex)),
            "subItems": clippedSubs.map { $0.toWireParameters() },
        ]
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
        for (idx, var item) in menuItems.prefix(G2DisplayLimits.maxMenuItems).enumerated() {
            var mid = max(1, item.itemId)
            while usedMenuIds.contains(mid) { mid += 1 }
            usedMenuIds.insert(mid)
            item.itemId = mid
            item.itemName = G2UTF8.sanitizeMenuLabel(item.itemName)
            item.position = idx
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

    init(scheduler: G2CommandScheduler) {
        self.scheduler = scheduler
    }

    func reset() {
        activeSpec = nil
        savedWorkspaceSpec = nil
        modalActive = false
        lastTextById.removeAll()
        lastColorById.removeAll()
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

    func popModal(fallbackSpec: G2PageSpec? = nil) {
        guard modalActive else { return }
        modalActive = false
        let restore = savedWorkspaceSpec ?? fallbackSpec?.validated()
        savedWorkspaceSpec = nil
        if let restore {
            commitToGlass(restore)
        }
    }

    private func commitToGlass(_ spec: G2PageSpec) {
        if let current = activeSpec,
           scheduler.hasPageLease,
           current.layoutSignature == spec.layoutSignature {
            for t in spec.textContainers {
                let bounded = G2UTF8.fitTail(t.content, maxBytes: G2DisplayLimits.maxUpdateTextBytes)
                let prev = lastTextById[t.id]
                let prevColor = lastColorById[t.id] ?? nil
                if prev != bounded || prevColor != t.textColor {
                    lastTextById[t.id] = bounded
                    lastColorById[t.id] = t.textColor
                    scheduler.enqueueTextUpdate(
                        containerId: t.id,
                        containerName: t.name,
                        content: bounded,
                        textColor: t.textColor
                    )
                }
            }
            for img in spec.imageContainers where !img.bmp4Data.isEmpty {
                scheduler.enqueueImageUpdate(
                    containerId: img.id,
                    containerName: img.name,
                    bmp4Data: img.bmp4Data
                )
            }
            activeSpec = spec
            return
        }

        let useCreate = !scheduler.hasPageLease || activeSpec == nil
        let cmdName = useCreate ? "createPage" : "rebuildPage"
        activeSpec = spec
        lastTextById.removeAll()
        lastColorById.removeAll()

        for t in spec.textContainers {
            let initial = G2UTF8.fit(t.content, maxBytes: G2DisplayLimits.maxCreateTextBytes)
            lastTextById[t.id] = initial
            lastColorById[t.id] = t.textColor
        }

        scheduler.enqueuePage(
            name: cmdName,
            parameters: spec.toWireParameters(includeWidgetId: useCreate)
        )

        // If any text container exceeds create/rebuild's 999 B initial cap,
        // push the full up-to-1,999 B text immediately via updateText.
        for t in spec.textContainers where t.content.utf8.count > G2DisplayLimits.maxCreateTextBytes {
            let extended = G2UTF8.fitTail(t.content, maxBytes: G2DisplayLimits.maxUpdateTextBytes)
            lastTextById[t.id] = extended
            scheduler.enqueueTextUpdate(
                containerId: t.id,
                containerName: t.name,
                content: extended,
                textColor: t.textColor
            )
        }

        for img in spec.imageContainers where !img.bmp4Data.isEmpty {
            scheduler.enqueueImageUpdate(
                containerId: img.id,
                containerName: img.name,
                bmp4Data: img.bmp4Data
            )
        }
    }
}

// MARK: - 6 Composable G2 Tool-Container Templates

enum GlassTemplates {
    /// 1. Original JOAT Home Overview: header + 3-line info + 5-line tab rail + 2px rule + plabel/pane + hint + native G2 menu.
    static func homeOverview(
        header: String,
        infoLines: [String],
        tabLines: [String],
        paneLabels: [String],
        paneValues: [String],
        hint: String,
        menuItems: [G2MenuItemSpec]
    ) -> G2PageSpec {
        G2PageSpec(
            textContainers: [
                G2TextContainerSpec(
                    id: 1, name: "header", x: 0, y: 0, width: 576, height: 31,
                    content: header, textColor: 2, paddingLength: 2
                ),
                G2TextContainerSpec(
                    id: 2, name: "info", x: 0, y: 31, width: 150, height: 85,
                    content: infoLines.joined(separator: "\n"), textColor: 1, paddingLength: 2
                ),
                G2TextContainerSpec(
                    id: 3, name: "tabs", x: 0, y: 116, width: 150, height: 141,
                    content: tabLines.joined(separator: "\n"), textColor: 1,
                    paddingLength: 2, isEventCapture: true
                ),
                G2TextContainerSpec(
                    id: 5, name: "rule", x: 153, y: 33, width: 2, height: 220,
                    content: " ", textColor: 1, borderWidth: 1, borderColor: 6, paddingLength: 0
                ),
                G2TextContainerSpec(
                    id: 6, name: "plabel", x: 158, y: 31, width: 96, height: 226,
                    content: paneLabels.joined(separator: "\n"), textColor: 1, paddingLength: 2
                ),
                G2TextContainerSpec(
                    id: 7, name: "pane", x: 254, y: 31, width: 322, height: 226,
                    content: paneValues.joined(separator: "\n"), textColor: 4, paddingLength: 2
                ),
                G2TextContainerSpec(
                    id: 4, name: "hint", x: 0, y: 257, width: 576, height: 31,
                    content: hint, textColor: 1, paddingLength: 2
                ),
            ],
            menuItems: menuItems
        )
    }

    /// Backwards-compatible shim forwarding to `homeOverview`.
    static func homeDashboard(
        status: String,
        tabs: [String],
        activeTabLabel: String,
        body: String,
        hint: String,
        menuItems: [G2MenuItemSpec]
    ) -> G2PageSpec {
        homeOverview(
            header: status,
            infoLines: [activeTabLabel],
            tabLines: tabs,
            paneLabels: [activeTabLabel],
            paneValues: [body],
            hint: hint,
            menuItems: menuItems
        )
    }

    /// 2. Live Voice, JOAT Conversation, & QuickNotes + Optional Bordered Cue / Tool Band.
    static func liveVoiceAndNotes(
        status: String,
        cueOrToolBand: String?,
        mainText: String,
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        var texts: [G2TextContainerSpec] = [
            G2TextContainerSpec(
                id: 1, name: "status", x: 0, y: 0, width: 576, height: 28,
                content: status, textColor: 2
            ),
        ]
        let hasBand = !(cueOrToolBand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if let band = cueOrToolBand, hasBand {
            texts.append(G2TextContainerSpec(
                id: 2, name: "cue", x: 0, y: 30, width: 576, height: 64,
                content: band, textColor: 3,
                borderWidth: 1, borderColor: 10, borderRadius: 6, paddingLength: 6
            ))
            texts.append(G2TextContainerSpec(
                id: 3, name: "stream", x: 0, y: 98, width: 576, height: 158,
                content: mainText, textColor: 4, paddingLength: 4, isEventCapture: true
            ))
        } else {
            texts.append(G2TextContainerSpec(
                id: 3, name: "stream", x: 0, y: 32, width: 576, height: 224,
                content: mainText, textColor: 4, paddingLength: 4, isEventCapture: true
            ))
        }
        texts.append(G2TextContainerSpec(
            id: 4, name: "hint", x: 0, y: 260, width: 576, height: 28,
            content: hint, textColor: 1
        ))
        return G2PageSpec(textContainers: texts, menuItems: menuItems)
    }

    /// 3a. Tool / MCP Detail Card (with optional live ToolProgress pod).
    static func detailCard(
        title: String,
        subtitle: String?,
        body: String,
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        var texts: [G2TextContainerSpec] = [
            G2TextContainerSpec(
                id: 1, name: "title", x: 0, y: 0, width: 576, height: 30,
                content: title, textColor: 4
            ),
        ]
        var bodyY = 34
        if let subtitle, !subtitle.isEmpty {
            texts.append(G2TextContainerSpec(
                id: 2, name: "sub", x: 0, y: 32, width: 576, height: 32,
                content: subtitle, textColor: 2
            ))
            bodyY = 66
        }
        texts.append(G2TextContainerSpec(
            id: 3, name: "body", x: 0, y: bodyY, width: 576, height: 256 - bodyY,
            content: body, textColor: 4,
            borderWidth: 1, borderColor: 8, borderRadius: 6, paddingLength: 8,
            isEventCapture: true
        ))
        texts.append(G2TextContainerSpec(
            id: 4, name: "hint", x: 0, y: 260, width: 576, height: 28,
            content: hint, textColor: 1
        ))
        return G2PageSpec(textContainers: texts, menuItems: menuItems)
    }

    /// 3b. List / Split Inspector (Mail, Messages, Reminders, QuickNotes, Tools/MCP).
    static func listOrSplitInspector(
        title: String,
        previewCard: String?,
        items: [String],
        hint: String,
        selectable: Bool = true,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        var texts: [G2TextContainerSpec] = [
            G2TextContainerSpec(
                id: 1, name: "title", x: 0, y: 0, width: 576, height: 28,
                content: title, textColor: 3
            ),
            G2TextContainerSpec(
                id: 4, name: "hint", x: 0, y: 260, width: 576, height: 28,
                content: hint, textColor: 1
            ),
        ]
        let listX: Int
        let listW: Int
        if let previewCard, !previewCard.isEmpty {
            texts.append(G2TextContainerSpec(
                id: 2, name: "preview", x: 0, y: 30, width: 256, height: 226,
                content: previewCard, textColor: 2,
                borderWidth: 1, borderColor: 8, borderRadius: 6, paddingLength: 8
            ))
            listX = 264
            listW = 312
        } else {
            listX = 0
            listW = 576
        }
        let list = G2ListContainerSpec(
            id: 10,
            name: "list",
            x: listX,
            y: 30,
            width: listW,
            height: 226,
            items: items,
            itemWidth: listW - 8,
            isItemSelectBorderEnabled: selectable,
            isEventCapture: true
        )
        return G2PageSpec(textContainers: texts, listContainers: [list], menuItems: menuItems)
    }

    /// 4. High-Contrast Approval / Confirm Modal (pushed cleanly onto modal stack).
    static func approvalModal(
        title: String,
        body: String,
        hint: String,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        G2PageSpec(
            textContainers: [
                G2TextContainerSpec(
                    id: 1, name: "mhead", x: 16, y: 14, width: 544, height: 34,
                    content: title, textColor: 4
                ),
                G2TextContainerSpec(
                    id: 2, name: "mbody", x: 16, y: 52, width: 544, height: 192,
                    content: body, textColor: 3,
                    borderWidth: 2, borderColor: 15, borderRadius: 8, paddingLength: 10,
                    isEventCapture: true
                ),
                G2TextContainerSpec(
                    id: 3, name: "mhint", x: 16, y: 252, width: 544, height: 28,
                    content: hint, textColor: 2
                ),
            ],
            menuItems: menuItems
        )
    }

    /// 5. Navigation Turn-by-Turn Guidance + 280x144 BMP4 Street/Route Tile.
    static func navigationGuidance(
        status: String,
        primary: String,
        secondary: String,
        etaFooter: String,
        mapBMP4: Data?,
        menuItems: [G2MenuItemSpec] = []
    ) -> G2PageSpec {
        var texts: [G2TextContainerSpec] = [
            G2TextContainerSpec(
                id: 1, name: "nhead", x: 0, y: 0, width: 576, height: 28,
                content: status, textColor: 2
            ),
            G2TextContainerSpec(
                id: 4, name: "nfoot", x: 0, y: 258, width: 576, height: 28,
                content: etaFooter, textColor: 2
            ),
        ]
        var images: [G2ImageContainerSpec] = []
        if let mapBMP4, !mapBMP4.isEmpty {
            images.append(G2ImageContainerSpec(
                id: 20, name: "navmap", x: 0, y: 32, width: 280, height: 144, bmp4Data: mapBMP4
            ))
            texts.append(G2TextContainerSpec(
                id: 2, name: "nturn", x: 288, y: 32, width: 288, height: 144,
                content: "\(primary)\n\n\(secondary)", textColor: 4,
                borderWidth: 1, borderColor: 10, borderRadius: 6, paddingLength: 8,
                isEventCapture: true
            ))
            texts.append(G2TextContainerSpec(
                id: 3, name: "nnext", x: 0, y: 182, width: 576, height: 72,
                content: secondary, textColor: 2, paddingLength: 4
            ))
        } else {
            texts.append(G2TextContainerSpec(
                id: 2, name: "nturn", x: 0, y: 32, width: 576, height: 222,
                content: "\(primary)\n\n\(secondary)", textColor: 4,
                borderWidth: 1, borderColor: 10, borderRadius: 6, paddingLength: 10,
                isEventCapture: true
            ))
        }
        return G2PageSpec(textContainers: texts, imageContainers: images, menuItems: menuItems)
    }

    /// 6. Native 8-Container Agent Terminal Command Deck.
    static func agentTerminalDeck(
        header: String,
        rosterBar: String,
        podText: String,
        streamDim: String,
        streamBright: String,
        footer: String,
        menuItems: [G2MenuItemSpec]
    ) -> G2PageSpec {
        G2PageSpec(
            textContainers: [
                G2TextContainerSpec(
                    id: 1, name: "head", x: 0, y: 0, width: 576, height: 30,
                    content: header, textColor: 2
                ),
                G2TextContainerSpec(
                    id: 32, name: "roster", x: 0, y: 30, width: 576, height: 30,
                    content: rosterBar, textColor: 3
                ),
                G2TextContainerSpec(
                    id: 33, name: "pod", x: 0, y: 62, width: 576, height: 56,
                    content: podText, textColor: 4,
                    borderWidth: 1, borderColor: 12, borderRadius: 6, paddingLength: 6
                ),
                G2TextContainerSpec(
                    id: 13, name: "tdim", x: 0, y: 120, width: 576, height: 46,
                    content: streamDim, textColor: 1
                ),
                G2TextContainerSpec(
                    id: 14, name: "tbright", x: 0, y: 168, width: 576, height: 90,
                    content: streamBright, textColor: 4, isEventCapture: true
                ),
                G2TextContainerSpec(
                    id: 7, name: "foot", x: 0, y: 260, width: 576, height: 28,
                    content: footer, textColor: 1
                ),
            ],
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
                "isEventCapture", "textColor", "zOrderIndex"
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
                "isEventCapture", "itemContainer", "zOrderIndex"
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
                "containerId", "containerName", "xPosition", "yPosition", "width", "height", "zOrderIndex"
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
            if data.count <= G2BMP4Encoder.headerByteCount ||
                data[0] != 0x42 || data[1] != 0x4D || data[10] != 118 || data[28] != 4 {
                errors.append("updateImage: invalid BMP4 header")
            }

        case "audioControl":
            if !(parameters["enabled"] is Bool) || Set(parameters.keys) != Set(["enabled"]) {
                errors.append("audioControl: expected exact {enabled: Bool}")
            }

        case "shutdownPage":
            if parameters["exitMode"].flatMap(isStrictInt) == nil || Set(parameters.keys) != Set(["exitMode"]) {
                errors.append("shutdownPage: expected exact {exitMode: Int}")
            }

        default:
            errors.append("Unknown EvenHub command '\(command)'")
        }
        return errors
    }
}
