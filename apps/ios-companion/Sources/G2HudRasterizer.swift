import Foundation
import CoreGraphics
import ImageIO

/// Pure-CPU (`Foundation` + `CoreGraphics` + `ImageIO`) 4-bit BMP4 rasterizer for
/// JOAT's original Even G2 HUD interfaces (`HeaderImage.ts`, `HomeImages.ts`,
/// `ReminderCard.ts`, `NavigationCard.ts`, `NavigationSchematic.ts`).
/// Zero Metal usage so background BLE updates while the iPhone is locked never crash.
final class G2HudRasterizer {
    static let shared = G2HudRasterizer()

    static let bright: UInt8 = 238
    static let support: UInt8 = 170
    static let chrome: UInt8 = 102
    static let quiet: UInt8 = 68
    static let unlitTab: UInt8 = 179

    static let evenScale: Double = 0.66
    static let evenFontLine: Double = 27.0
    static let evenWordSpace: Double = 1.5
    static let headerHeight: Int = 24
    static let homeColumnWidth: Int = 150
    /// Single Source of Truth for Overview left-column static tabs tile (`home-bot`):
    /// - Top-left (`Date`, `Weather`, `Unread`) renders as 0-byte firmware font `info` (`id: 2`).
    /// - `home-bot` (`120x134` = `8,158 B` <= `8,192 B` = 2 chunks, 8-px aligned = zero BMP4 scanline padding):
    ///   hardware-proven Mode 0 dimensions at `x: 18, y: 116`, keeping all 5 tab icons + `"Notifications"` unclipped.
    static let homeTopWidth: Int = 144
    static let homeTopHeight: Int = 80
    static let homeBotX: Int = 18
    static let homeBotY: Int = 116
    static let homeBotWidth: Int = 120
    static let homeBotHeight: Int = 134
    static let homeColumnTileHeight: Int = 116
    static let underCardAlpha: Double = 0.45

    // MARK: - Even Font Atlas

    private struct Atlas {
        let width: Int
        let height: Int
        let lineHeight: Int
        let pixels: [UInt8]
        /// codepoint -> (x, y, cellWidth, advance)
        let glyphs: [UInt32: (x: Int, y: Int, w: Int, adv: Int)]
    }

    /// Dedicated background queue for file I/O (`even-font.png` atlas loading) and heavy
    /// CoreGraphics + BMP4 rasterization per `enterprise-ios-sdk.md:482-483` ("All SDK methods
    /// and callbacks use the main queue. Do file loading, heavy image preparation and PCM
    /// consumers outside that queue, then submit results on it.").
    static let renderQueue = DispatchQueue(label: "com.joat.g2.hud.raster", qos: .userInitiated)

    private let cacheLock = NSLock()
    private var atlasLoaded = false
    private var _atlas: Atlas?
    private var tileCache: [String: Data] = [:]
    private var tileCacheOrder: [String] = []
    private let maxCachedTiles = 96

    private var atlas: Atlas? {
        cacheLock.lock()
        if atlasLoaded {
            let existing = _atlas
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()
        let loaded = Self.loadAtlas()
        cacheLock.lock()
        if !atlasLoaded {
            _atlas = loaded
            atlasLoaded = true
        }
        let result = _atlas
        cacheLock.unlock()
        return result
    }

    private init() {}

    /// Loads `even-font.json` + `even-font.png` off the main queue so cold HUD renders never block CoreBluetooth.
    func prewarmInBackground() {
        Self.renderQueue.async { [weak self] in
            _ = self?.atlas
        }
    }

    private func cachedValue(for key: String) -> Data? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return tileCache[key]
    }

    private func cached(_ key: String, build: () -> Data?) -> Data {
        if let hit = cachedValue(for: key) { return hit }
        let data = build() ?? Data()
        cacheLock.lock()
        if tileCache[key] == nil {
            if tileCache.count >= maxCachedTiles, let oldest = tileCacheOrder.first {
                tileCacheOrder.removeFirst()
                tileCache.removeValue(forKey: oldest)
            }
            tileCache[key] = data
            tileCacheOrder.append(key)
        }
        let stored = tileCache[key] ?? data
        cacheLock.unlock()
        return stored
    }

    func isHeaderSpineCached(
        clock: String,
        label: String,
        activities: [String] = [],
        micOpen: Bool,
        battery: Int? = nil,
        charging: Bool = false
    ) -> Bool {
        let actKey = activities.joined(separator: "·")
        let key = "hdr288|\(clock)|\(label)|\(actKey)|\(micOpen)|\(battery ?? -1)|\(charging)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return tileCache[key + "|L"] != nil && tileCache[key + "|R"] != nil
    }

    func isHomeTabsTileCached(
        tabs: [(key: String, label: String)],
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Bool {
        let tabSig = tabs.map { "\($0.key):\($0.label)" }.joined(separator: ",")
        let botKey = "hbot120|\(tabSig)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        return cachedValue(for: botKey) != nil
    }

    func isHomeStaticTilesCached(
        date: String,
        weather: String,
        unread: Int,
        tabs: [(key: String, label: String)],
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Bool {
        let topKey = "htop80|\(date)|\(weather)|\(unread)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        let tabSig = tabs.map { "\($0.key):\($0.label)" }.joined(separator: ",")
        let botKey = "hbot120|\(tabSig)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return tileCache[topKey] != nil && tileCache[botKey] != nil
    }

    func isReminderCardCached(
        from raw: [String: Any]?,
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Bool {
        let late = (raw?["late"] as? Int) ?? 0
        let today = (raw?["today"] as? Int) ?? 0
        let tomorrow = (raw?["tomorrow"] as? Int) ?? 0
        let later = (raw?["later"] as? Int) ?? 0
        let undated = (raw?["undated"] as? Int) ?? 0
        let title = (raw?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dueMs = (raw?["dueUnixMs"] as? NSNumber)?.doubleValue
        let allDay = (raw?["allDay"] as? Bool) ?? false
        let key = "rem|\(late)|\(today)|\(tomorrow)|\(later)|\(undated)|\(title)|\(Int(dueMs ?? 0))|\(allDay)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        return cachedValue(for: key) != nil
    }

    func isNavigationTilesCached(
        maneuver: String,
        mode: String,
        geometry: [(lat: Double, lon: Double)],
        position: (lat: Double, lon: Double)?,
        heading: Double?,
        speedMps: Double?,
        progressM: Double?,
        maneuverAlongM: Double?,
        maneuverLabel: String?,
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Bool {
        let badgeKey = "navb|\(maneuver)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        let q = Self.quantizeNavigationSchematic(
            mode: mode,
            geometry: geometry,
            position: position,
            heading: heading,
            speedMps: speedMps,
            progressM: progressM,
            maneuverAlongM: maneuverAlongM
        )
        let mapKey = "navm|\(q.cacheKey)|\(maneuverLabel ?? "")|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return tileCache[badgeKey] != nil && tileCache[mapKey] != nil
    }

    private static func loadAtlas() -> Atlas? {
        let jsonURL = resolveAssetURL(name: "even-font", ext: "json")
        let pngURL = resolveAssetURL(name: "even-font", ext: "png")
        guard let jsonURL, let pngURL,
              let jsonData = try? Data(contentsOf: jsonURL),
              let raw = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let rawGlyphs = raw["glyphs"] as? [String: [Int]],
              let src = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cg.width
        let h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h)
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var glyphs: [UInt32: (Int, Int, Int, Int)] = [:]
        for (k, arr) in rawGlyphs where arr.count >= 4 {
            if let cp = UInt32(k) {
                glyphs[cp] = (arr[0], arr[1], arr[2], arr[3])
            }
        }
        let lh = (raw["lineHeight"] as? Int) ?? 27
        return Atlas(width: w, height: h, lineHeight: lh, pixels: buf, glyphs: glyphs)
    }

    private static func resolveAssetURL(name: String, ext: String) -> URL? {
        if let u = Bundle.main.url(forResource: name, withExtension: ext) {
            return u
        }
        let here = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // ios-companion
            .deletingLastPathComponent() // apps
            .appendingPathComponent("hub-plugin/src/assets/\(name).\(ext)")
        if FileManager.default.fileExists(atPath: here.path) {
            return here
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apps/hub-plugin/src/assets/\(name).\(ext)")
        return FileManager.default.fileExists(atPath: cwd.path) ? cwd : nil
    }

    // MARK: - Even Font Measurement & Crisp Blit

    func evenLineHeight(scale: Double = evenScale) -> Double {
        Self.evenFontLine * scale
    }

    func evenTextWidth(_ text: String, scale: Double = evenScale, wordSpace: Double = evenWordSpace) -> Double {
        guard !text.isEmpty else { return 0 }
        let ws = scale < 0.99 ? wordSpace : 0.0
        var total = 0.0
        for scalar in text.unicodeScalars {
            if scalar.value == 32 {
                total += 8.0 * scale + ws
            } else if let g = atlas?.glyphs[scalar.value] {
                total += Double(g.adv) * scale
            } else {
                total += 11.0 * scale
            }
        }
        return total
    }

    func fitOneLineEven(_ text: String, maxWidth: Double, scale: Double = evenScale) -> String {
        let compact = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !compact.isEmpty else { return "" }
        if evenTextWidth(compact, scale: scale) <= maxWidth { return compact }
        let chars = Array(compact)
        var lo = 0
        var hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            let candidate = String(chars.prefix(mid)).trimmingCharacters(in: .whitespaces) + "…"
            if evenTextWidth(candidate, scale: scale) <= maxWidth {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo > 0 ? String(chars.prefix(lo)).trimmingCharacters(in: .whitespaces) + "…" : ""
    }

    func wrapEven(_ text: String, maxWidth: Double, scale: Double = evenScale) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var lines: [String] = []
        var line = ""
        for word in words {
            let candidate = line.isEmpty ? word : "\(line) \(word)"
            if evenTextWidth(candidate, scale: scale) <= maxWidth {
                line = candidate
            } else {
                if !line.isEmpty { lines.append(line) }
                line = word
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    private func drawEvenText(
        _ text: String,
        into buf: inout [UInt8],
        bufW: Int,
        bufH: Int,
        x: Double,
        y: Double,
        brightness: UInt8,
        scale: Double = evenScale
    ) {
        guard let atlas else { return }
        let ws = scale < 0.99 ? Self.evenWordSpace : 0.0
        var cursorX = x
        let dstH = max(1, Int((Double(atlas.lineHeight) * scale).rounded()))
        for scalar in text.unicodeScalars {
            if scalar.value == 32 {
                cursorX += 8.0 * scale + ws
                continue
            }
            guard let g = atlas.glyphs[scalar.value] else {
                cursorX += 11.0 * scale
                continue
            }
            let dstW = max(1, Int((Double(g.w) * scale).rounded()))
            let startX = Int(cursorX.rounded())
            let startY = Int(y.rounded())
            for dy in 0..<dstH {
                let py = startY + dy
                guard py >= 0 && py < bufH else { continue }
                let sy0 = Int(floor(Double(dy) / scale))
                let sy1 = min(atlas.lineHeight - 1, max(sy0, Int(floor(Double(dy + 1) / scale)) - 1))
                for dx in 0..<dstW {
                    let px = startX + dx
                    guard px >= 0 && px < bufW else { continue }
                    let sx0 = Int(floor(Double(dx) / scale))
                    let sx1 = min(g.w - 1, max(sx0, Int(floor(Double(dx + 1) / scale)) - 1))
                    var peak: UInt8 = 0
                    for sy in sy0...sy1 {
                        let ay = g.y + sy
                        guard ay >= 0 && ay < atlas.height else { continue }
                        for sx in sx0...sx1 {
                            let ax = g.x + sx
                            guard ax >= 0 && ax < atlas.width else { continue }
                            let v = atlas.pixels[ay * atlas.width + ax]
                            if v > peak { peak = v }
                        }
                    }
                    // Crisp 1px stroke quantization matching EvenFont crispGlyph
                    if peak >= 96 {
                        let outVal = UInt8((Int(brightness) * Int(peak)) / 255)
                        let idx = py * bufW + px
                        if outVal > buf[idx] { buf[idx] = outVal }
                    }
                }
            }
            cursorX += Double(g.adv) * scale
        }
    }

    // MARK: - Top-Down CGContext Canvas Helper

    private func withTopDownContext(width: Int, height: Int, into buf: inout [UInt8], draw: (CGContext) -> Void) {
        buf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setAllowsAntialiasing(true)
            draw(ctx)
        }
    }

    // MARK: - Vector Icons

    enum IconKind: String {
        case microphone
        case microphoneSlash
        case batteryFull
        case batteryHigh
        case batteryMedium
        case batteryLow
        case batteryEmpty
        case batteryCharging
        case weather
        case messages
        case notifications
        case planner
        case news
        case pomodoro
        case quicknotes
    }

    private func drawIcon(
        _ kind: IconKind,
        into buf: inout [UInt8],
        bufW: Int,
        bufH: Int,
        x: Double,
        y: Double,
        size: Double,
        brightness: UInt8
    ) {
        withTopDownContext(width: bufW, height: bufH, into: &buf) { ctx in
            let g = CGFloat(brightness) / 255.0
            ctx.setStrokeColor(gray: g, alpha: 1.0)
            ctx.setFillColor(gray: g, alpha: 1.0)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let s = CGFloat(size)
            let ox = CGFloat(x)
            let oy = CGFloat(y)
            ctx.setLineWidth(max(1.2, s * 0.1))

            switch kind {
            case .microphone, .microphoneSlash:
                // Capsule head
                let capW = s * 0.36
                let capH = s * 0.50
                let capRect = CGRect(x: ox + (s - capW) / 2, y: oy + s * 0.08, width: capW, height: capH)
                ctx.addPath(CGPath(roundedRect: capRect, cornerWidth: capW / 2, cornerHeight: capW / 2, transform: nil))
                ctx.strokePath()
                // Cup arc
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ox + s / 2, y: oy + s * 0.44), radius: s * 0.30, startAngle: 0, endAngle: .pi, clockwise: false)
                ctx.strokePath()
                // Stem & base
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s / 2, y: oy + s * 0.74))
                ctx.addLine(to: CGPoint(x: ox + s / 2, y: oy + s * 0.92))
                ctx.move(to: CGPoint(x: ox + s * 0.30, y: oy + s * 0.92))
                ctx.addLine(to: CGPoint(x: ox + s * 0.70, y: oy + s * 0.92))
                ctx.strokePath()
                if kind == .microphoneSlash {
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: ox + s * 0.15, y: oy + s * 0.15))
                    ctx.addLine(to: CGPoint(x: ox + s * 0.85, y: oy + s * 0.88))
                    ctx.strokePath()
                }

            case .batteryFull, .batteryHigh, .batteryMedium, .batteryLow, .batteryEmpty, .batteryCharging:
                let bw = s * 0.78
                let bh = s * 0.56
                let bx = ox + s * 0.05
                let by = oy + (s - bh) / 2
                ctx.addPath(CGPath(roundedRect: CGRect(x: bx, y: by, width: bw, height: bh), cornerWidth: 2, cornerHeight: 2, transform: nil))
                ctx.strokePath()
                // Terminal nub
                ctx.fill(CGRect(x: bx + bw + 1, y: oy + s * 0.36, width: max(1.5, s * 0.10), height: s * 0.28))
                let innerW = bw - 4
                let innerH = bh - 4
                let fillFraction: CGFloat = {
                    switch kind {
                    case .batteryFull: return 1.0
                    case .batteryHigh: return 0.75
                    case .batteryMedium: return 0.50
                    case .batteryLow: return 0.25
                    case .batteryEmpty: return 0.10
                    case .batteryCharging: return 0.65
                    default: return 0.5
                    }
                }()
                ctx.fill(CGRect(x: bx + 2, y: by + 2, width: max(1, innerW * fillFraction), height: innerH))

            case .weather:
                // Sun circle upper-left + cloud lower-right
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ox + s * 0.34, y: oy + s * 0.36), radius: s * 0.18, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                ctx.strokePath()
                let cloudRect = CGRect(x: ox + s * 0.24, y: oy + s * 0.48, width: s * 0.66, height: s * 0.36)
                ctx.addPath(CGPath(roundedRect: cloudRect, cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil))
                ctx.strokePath()

            case .messages:
                let r = CGRect(x: ox + s * 0.10, y: oy + s * 0.14, width: s * 0.80, height: s * 0.60)
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.26, y: oy + s * 0.74))
                ctx.addLine(to: CGPoint(x: ox + s * 0.18, y: oy + s * 0.90))
                ctx.addLine(to: CGPoint(x: ox + s * 0.44, y: oy + s * 0.74))
                ctx.strokePath()

            case .notifications:
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ox + s * 0.5, y: oy + s * 0.42), radius: s * 0.26, startAngle: .pi, endAngle: 0, clockwise: false)
                ctx.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.72))
                ctx.addLine(to: CGPoint(x: ox + s * 0.16, y: oy + s * 0.72))
                ctx.closePath()
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.40, y: oy + s * 0.84))
                ctx.addLine(to: CGPoint(x: ox + s * 0.60, y: oy + s * 0.84))
                ctx.strokePath()

            case .planner:
                let r = CGRect(x: ox + s * 0.14, y: oy + s * 0.14, width: s * 0.72, height: s * 0.72)
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: 2, cornerHeight: 2, transform: nil))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.30, y: oy + s * 0.52))
                ctx.addLine(to: CGPoint(x: ox + s * 0.44, y: oy + s * 0.66))
                ctx.addLine(to: CGPoint(x: ox + s * 0.72, y: oy + s * 0.34))
                ctx.strokePath()

            case .news:
                let r = CGRect(x: ox + s * 0.12, y: oy + s * 0.16, width: s * 0.76, height: s * 0.68)
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: 2, cornerHeight: 2, transform: nil))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.28, y: oy + s * 0.38))
                ctx.addLine(to: CGPoint(x: ox + s * 0.72, y: oy + s * 0.38))
                ctx.move(to: CGPoint(x: ox + s * 0.28, y: oy + s * 0.58))
                ctx.addLine(to: CGPoint(x: ox + s * 0.62, y: oy + s * 0.58))
                ctx.strokePath()

            case .pomodoro:
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ox + s * 0.5, y: oy + s * 0.54), radius: s * 0.34, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.38, y: oy + s * 0.10))
                ctx.addLine(to: CGPoint(x: ox + s * 0.62, y: oy + s * 0.10))
                ctx.move(to: CGPoint(x: ox + s * 0.50, y: oy + s * 0.54))
                ctx.addLine(to: CGPoint(x: ox + s * 0.50, y: oy + s * 0.34))
                ctx.strokePath()

            case .quicknotes:
                let r = CGRect(x: ox + s * 0.14, y: oy + s * 0.18, width: s * 0.64, height: s * 0.68)
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: 2, cornerHeight: 2, transform: nil))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox + s * 0.44, y: oy + s * 0.56))
                ctx.addLine(to: CGPoint(x: ox + s * 0.86, y: oy + s * 0.14))
                ctx.strokePath()
            }
        }
    }

    // MARK: - 1. 576x24 Spine Header (Two 288x24 BMP4 Tiles)

    func renderHeaderSpine(
        clock: String,
        label: String,
        activities: [String] = [],
        micOpen: Bool,
        battery: Int? = nil,
        charging: Bool = false
    ) -> (left: Data, right: Data) {
        let actKey = activities.joined(separator: "·")
        let key = "hdr288|\(clock)|\(label)|\(actKey)|\(micOpen)|\(battery ?? -1)|\(charging)"
        let leftKey = key + "|L"
        let rightKey = key + "|R"
        if let l = cachedValue(for: leftKey), let r = cachedValue(for: rightKey) {
            return (l, r)
        }

        let w = 576
        let h = Self.headerHeight
        var full = [UInt8](repeating: 0, count: w * h)
        let top = 12.0 - evenLineHeight() / 2.0

        drawEvenText(clock.isEmpty ? "--:--" : clock, into: &full, bufW: w, bufH: h, x: 30, y: top, brightness: Self.support)
        let cleanLabel = fitOneLineEven(label.uppercased(), maxWidth: 192)
        drawEvenText(cleanLabel, into: &full, bufW: w, bufH: h, x: 95, y: top, brightness: Self.support)

        let micX: Double = 486
        let chips = activities.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if !chips.isEmpty {
            let text = fitOneLineEven(chips.joined(separator: " · "), maxWidth: 180) // activityRightX(476) - activityLeftX(296)
            let tw = evenTextWidth(text)
            drawEvenText(text, into: &full, bufW: w, bufH: h, x: 476.0 - tw, y: top, brightness: Self.support)
        }

        drawIcon(
            micOpen ? .microphone : .microphoneSlash,
            into: &full, bufW: w, bufH: h,
            x: micX, y: 5, size: 14,
            brightness: micOpen ? Self.support : Self.quiet
        )

        if let rawBattery = battery {
            let batLevel = max(0, min(100, rawBattery))
            let batIcon: IconKind = {
                if charging { return .batteryCharging }
                if batLevel >= 90 { return .batteryFull }
                if batLevel >= 60 { return .batteryHigh }
                if batLevel >= 30 { return .batteryMedium }
                if batLevel > 15 { return .batteryLow }
                return .batteryEmpty
            }()
            drawIcon(batIcon, into: &full, bufW: w, bufH: h, x: 536, y: 3, size: 18, brightness: Self.support)
            if !charging && batLevel <= 15 {
                let pct = "\(batLevel)%"
                let pw = evenTextWidth(pct)
                drawEvenText(pct, into: &full, bufW: w, bufH: h, x: 530 - pw, y: top, brightness: Self.support)
            }
        }

        // Hardware-proven 1:1 `HeaderImage.ts:19-20, 44-45` full `288x24` halves (`rowStride = 144 B`,
        // 1 chunk = `3,574 B` each in Mode 0 BMP4) at `(0, 0)` and `(288, 0)` — zero dynamic box resize
        // across `:00` clock ticks or activity chips and 100% compatible with G2 firmware LVGL.
        let halfW = 288
        var leftPixels = [UInt8](repeating: 0, count: halfW * h)
        var rightPixels = [UInt8](repeating: 0, count: halfW * h)
        for row in 0..<h {
            let srcRow = row * w
            let dstRow = row * halfW
            leftPixels[dstRow..<(dstRow + halfW)] = full[srcRow..<(srcRow + halfW)]
            rightPixels[dstRow..<(dstRow + halfW)] = full[(srcRow + halfW)..<(srcRow + w)]
        }
        let lData = cached(leftKey) { G2BMP4Encoder.encodeGray8Pixels(leftPixels, width: halfW, height: h) }
        let rData = cached(rightKey) { G2BMP4Encoder.encodeGray8Pixels(rightPixels, width: halfW, height: h) }
        return (lData, rData)
    }

    // MARK: - 2. Home Left Column Static Tiles (0 Image Bytes Sent on Tab Swipe)

    private static func applyVerticalClipAndDim(
        _ buf: inout [UInt8],
        width: Int,
        height: Int,
        pageY: Int,
        clipTop: Int?,
        clipBottom: Int?,
        dim: Bool
    ) {
        if let ct = clipTop {
            let cutRows = max(0, min(height, ct - pageY))
            if cutRows > 0 {
                for i in 0..<(cutRows * width) { buf[i] = 0 }
            }
        }
        if let cb = clipBottom {
            let keepRows = max(0, min(height, cb - pageY))
            if keepRows < height {
                for i in (keepRows * width)..<(height * width) { buf[i] = 0 }
            }
        }
        if dim {
            let factor = Self.underCardAlpha
            for i in 0..<buf.count where buf[i] > 0 {
                buf[i] = UInt8(max(0, min(255, Int((Double(buf[i]) * factor).rounded()))))
            }
        }
    }

    /// Renders Home's exact 66% Even-font + icon left column as TWO static tiles:
    /// - `home-top` (`150x92` at `x: 0, y: 24`): date, weather icon+text, unread icon+text.
    /// - `home-bot` (`132x138` at `x: 18, y: 116`): all 5 tabs with icons at 27 px pitch,
    ///   aligned dead-center with the 18 px `tab-cursor` firmware text column at `x: 0`.
    /// Because `home-bot` never embeds the active selection highlight, every tab swipe sends
    /// ZERO image bytes over BLE while preserving the exact Even-font + icon aesthetic.
    /// When `clipTop` / `clipBottom` / `dim` are set (beneath a NotificationCard or JOAT box),
    /// intersecting rows are omitted whole (never sliced mid-glyph) and dimmed to 0.45x.
    /// Renders Home's 5-tab icon+label rail (`home-bot`, `104x132` at `x: 18, y: 116`) as the
    /// sole left-column image tile while top-left (`Date`, `Weather`, `Unread`) uses firmware fonts.
    func renderHomeTabsTile(
        tabs: [(key: String, label: String)],
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Data {
        let w = Self.homeBotWidth
        let h = Self.homeBotHeight
        let tabSig = tabs.map { "\($0.key):\($0.label)" }.joined(separator: ",")
        let botKey = "hbot120|\(tabSig)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        return cached(botKey) {
            var buf = [UInt8](repeating: 0, count: w * h)
            let pageY = Self.homeBotY // 116 (pixel-aligned with tab-cursor)
            let lineH = evenLineHeight()
            let pitch = 27.0
            let railTop = 6.0
            let level: UInt8 = dim
                ? UInt8((Double(Self.bright) * Self.underCardAlpha).rounded())
                : Self.bright
            let rightMargin = Double(w - 2)
            for (idx, tab) in tabs.prefix(5).enumerated() {
                let rowY = railTop + Double(idx) * pitch
                let rowPageTop = Double(pageY) + rowY
                let rowPageBot = rowPageTop + lineH
                if let ct = clipTop, rowPageTop < Double(ct) { continue }
                if let cb = clipBottom, rowPageBot > Double(cb) { continue }
                let icon: IconKind = {
                    switch tab.key {
                    case "notifications": return .notifications
                    case "planner": return .planner
                    case "news": return .news
                    case "pomodoro": return .pomodoro
                    default: return .quicknotes
                    }
                }()
                drawIcon(icon, into: &buf, bufW: w, bufH: h, x: 2, y: rowY + 2, size: 13, brightness: level)
                let label = fitOneLineEven(tab.label, maxWidth: rightMargin - 20)
                drawEvenText(label, into: &buf, bufW: w, bufH: h, x: 20, y: rowY, brightness: level)
            }
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: w, height: h)
        }
    }

    func renderHomeStaticTiles(
        date: String,
        weather: String,
        unread: Int,
        tabs: [(key: String, label: String)],
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> (top: Data, bottom: Data) {
        let topData = renderHomeTop(
            date: date,
            weather: weather,
            unread: unread,
            clipTop: clipTop,
            clipBottom: clipBottom,
            dim: dim
        )
        let botData = renderHomeTabsTile(
            tabs: tabs,
            clipTop: clipTop,
            clipBottom: clipBottom,
            dim: dim
        )
        return (topData, botData)
    }

    func renderHomeTop(
        date: String,
        weather: String,
        unread: Int,
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Data {
        let w = Self.homeTopWidth
        let h = Self.homeTopHeight
        let topKey = "htop80|\(date)|\(weather)|\(unread)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        return cached(topKey) {
            var buf = [UInt8](repeating: 0, count: w * h)
            let pageY = Self.headerHeight // 24
            let lineH = evenLineHeight()
            let level: UInt8 = dim
                ? UInt8((Double(Self.bright) * Self.underCardAlpha).rounded())
                : Self.bright
            let rightMargin = Double(w - 10)
            var y = 6.0
            func rowVisible(_ localY: Double) -> Bool {
                let top = Double(pageY) + localY
                let bot = top + lineH
                if let ct = clipTop, top < Double(ct) { return false }
                if let cb = clipBottom, bot > Double(cb) { return false }
                return true
            }
            if !date.isEmpty {
                if rowVisible(y) {
                    let d = fitOneLineEven(date, maxWidth: rightMargin - 12)
                    drawEvenText(d, into: &buf, bufW: w, bufH: h, x: 12, y: y, brightness: level)
                }
                y += 26
            }
            if !weather.isEmpty {
                if rowVisible(y) {
                    drawIcon(.weather, into: &buf, bufW: w, bufH: h, x: 12, y: y + 2, size: 13, brightness: level)
                    let wx = fitOneLineEven(weather, maxWidth: rightMargin - 31)
                    drawEvenText(wx, into: &buf, bufW: w, bufH: h, x: 31, y: y, brightness: level)
                }
                y += 24
            }
            if unread > 0 {
                if rowVisible(y) {
                    drawIcon(.messages, into: &buf, bufW: w, bufH: h, x: 12, y: y + 2, size: 13, brightness: level)
                    let ux = fitOneLineEven("\(unread) unread", maxWidth: rightMargin - 31)
                    drawEvenText(ux, into: &buf, bufW: w, bufH: h, x: 31, y: y, brightness: level)
                }
            }
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: w, height: h)
        }
    }

    // Legacy 2-tile helper kept for compatibility with existing rasterizer tests.
    func renderHomeColumn(
        date: String,
        weather: String,
        unread: Int,
        tabs: [(key: String, label: String)],
        activeTab: String
    ) -> (top: Data, bottom: Data) {
        let w = Self.homeColumnWidth
        let h = Self.homeColumnTileHeight

        let topKey = "htop|\(date)|\(weather)|\(unread)"
        let topData = cached(topKey) {
            var buf = [UInt8](repeating: 0, count: w * h)
            let rightMargin = Double(w - 16)
            var y = 10.0
            if !date.isEmpty {
                let d = fitOneLineEven(date, maxWidth: rightMargin - 16)
                drawEvenText(d, into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: Self.bright)
                y += 26
            }
            if !weather.isEmpty {
                drawIcon(.weather, into: &buf, bufW: w, bufH: h, x: 16, y: y + 2, size: 13, brightness: Self.bright)
                let wx = fitOneLineEven(weather, maxWidth: rightMargin - 35)
                drawEvenText(wx, into: &buf, bufW: w, bufH: h, x: 35, y: y, brightness: Self.bright)
                y += 24
            }
            if unread > 0 {
                drawIcon(.messages, into: &buf, bufW: w, bufH: h, x: 16, y: y + 2, size: 13, brightness: Self.bright)
                let ux = fitOneLineEven("\(unread) unread", maxWidth: rightMargin - 35)
                drawEvenText(ux, into: &buf, bufW: w, bufH: h, x: 35, y: y, brightness: Self.bright)
            }
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: w, height: h)
        }

        let tabSig = tabs.map { "\($0.key):\($0.label)" }.joined(separator: ",")
        let botKey = "hbot|\(tabSig)|\(activeTab)"
        let botData = cached(botKey) {
            var buf = [UInt8](repeating: 0, count: w * h)
            let rightMargin = Double(w - 16)
            let pitch = 22.0
            let railTop = 6.0
            let lineH = evenLineHeight()
            for (idx, tab) in tabs.prefix(5).enumerated() {
                let rowY = railTop + Double(idx) * pitch
                let active = (tab.key == activeTab)
                let level = active ? Self.bright : Self.unlitTab
                let icon: IconKind = {
                    switch tab.key {
                    case "notifications": return .notifications
                    case "planner": return .planner
                    case "news": return .news
                    case "pomodoro": return .pomodoro
                    default: return .quicknotes
                    }
                }()
                drawIcon(icon, into: &buf, bufW: w, bufH: h, x: 16, y: rowY + 2, size: 13, brightness: level)
                let label = fitOneLineEven(tab.label, maxWidth: rightMargin - 35)
                drawEvenText(label, into: &buf, bufW: w, bufH: h, x: 35, y: rowY, brightness: level)
                if active && !label.isEmpty {
                    let lw = Int(evenTextWidth(label).rounded())
                    let barY = Int((rowY + ceil(lineH) + 1).rounded())
                    for by in barY..<(barY + 2) where by >= 0 && by < h {
                        for bx in 35..<min(w - 4, 35 + lw) {
                            buf[by * w + bx] = Self.bright
                        }
                    }
                }
            }
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: w, height: h)
        }
        return (topData, botData)
    }

    // MARK: - 3. Reminders Left Image Card (288x144 BMP4)

    func renderReminderCard(
        from raw: [String: Any]?,
        now: Date = Date(),
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false
    ) -> Data {
        let w = 288
        let h = 144
        let late = (raw?["late"] as? Int) ?? 0
        let today = (raw?["today"] as? Int) ?? 0
        let tomorrow = (raw?["tomorrow"] as? Int) ?? 0
        let later = (raw?["later"] as? Int) ?? 0
        let undated = (raw?["undated"] as? Int) ?? 0
        let title = (raw?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dueMs = (raw?["dueUnixMs"] as? NSNumber)?.doubleValue
        let allDay = (raw?["allDay"] as? Bool) ?? false

        let key = "rem|\(late)|\(today)|\(tomorrow)|\(later)|\(undated)|\(title)|\(Int(dueMs ?? 0))|\(allDay)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        return cached(key) {
            var buf = [UInt8](repeating: 0, count: w * h)
            // Exact `ReminderCard.ts:211-214`: under a floating card or overlay, omit the outline
            // whole (`if (mark.frame) return false`) so it is never sliced into an open U-shape.
            if clipTop == nil && clipBottom == nil {
                withTopDownContext(width: w, height: h, into: &buf) { ctx in
                    ctx.setStrokeColor(gray: CGFloat(Self.chrome) / 255.0, alpha: 1.0)
                    ctx.setLineWidth(2)
                    ctx.addPath(CGPath(roundedRect: CGRect(x: 5, y: 3, width: w - 10, height: h - 6), cornerWidth: 10, cornerHeight: 10, transform: nil))
                    ctx.strokePath()
                }
            }

            let innerW = Double(w - 32)
            let lineH = evenLineHeight()
            let bigH = evenLineHeight(scale: 1.0)

            let more = later + undated
            let countParts = [
                late > 0 ? "\(late) late" : "",
                today > 0 ? "\(today) today" : "",
                tomorrow > 0 ? "\(tomorrow) tmrw" : "",
                more > 0 ? "\(more) more" : "",
            ].filter { !$0.isEmpty }
            let counts = countParts.isEmpty ? "nothing else open" : countParts.joined(separator: " · ")

            let when: String
            let displayTitle: String
            let countdownText: String
            if !title.isEmpty, let dueMs {
                let dueDate = Date(timeIntervalSince1970: dueMs / 1000.0)
                let cal = Calendar.current
                let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: dueDate)).day ?? 0
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US")
                df.dateFormat = "h:mm a"
                let dayWord: String = days == 0 ? "Today" : (days == 1 ? "Tomorrow" : "\(days)d")
                when = allDay ? dayWord : (days == 0 ? df.string(from: dueDate) : "\(dayWord) \(df.string(from: dueDate))")
                displayTitle = title
                let mins = Int((dueDate.timeIntervalSince(now) / 60.0).rounded(.down))
                if allDay {
                    countdownText = days <= 0 ? "today" : (days == 1 ? "tomorrow" : "in \(days) days")
                } else if mins < 1 {
                    countdownText = "due now"
                } else if mins < 60 {
                    countdownText = "in \(mins) min"
                } else if mins < 24 * 60 {
                    let hh = mins / 60
                    let mm = mins % 60
                    countdownText = mm == 0 ? "in \(hh) h" : "in \(hh) h \(mm) min"
                } else {
                    countdownText = days == 1 ? "tomorrow" : "in \(days) days"
                }
            } else {
                when = late > 0 ? "Only late ones" : "Nothing due"
                displayTitle = late > 0 ? "Tap one on the right to mark it done." : "Say: remind me to … at …"
                countdownText = ""
            }

            let pageY = 35.0
            func rowVisible(_ localY: Double, rowH: Double) -> Bool {
                let top = pageY + localY
                let bot = top + rowH
                if let ct = clipTop, top < Double(ct) { return false }
                if let cb = clipBottom, bot > Double(cb) { return false }
                return true
            }
            var y = 8.0
            if rowVisible(y, rowH: lineH) {
                drawEvenText("NEXT", into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: 153)
            }
            y += lineH
            if rowVisible(y, rowH: bigH) {
                drawEvenText(fitOneLineEven(when, maxWidth: innerW, scale: 1.0), into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: Self.bright, scale: 1.0)
            }
            y += bigH + 2
            let wrapped = wrapEven(displayTitle, maxWidth: innerW)
            for line in wrapped.prefix(2) {
                if rowVisible(y, rowH: lineH) {
                    drawEvenText(line, into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: 220)
                }
                y += lineH
            }
            if wrapped.count < 2 { y += lineH }
            if !countdownText.isEmpty, rowVisible(y, rowH: lineH) {
                drawEvenText(fitOneLineEven(countdownText, maxWidth: innerW), into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: 190)
            }
            y += lineH
            if rowVisible(y, rowH: lineH) {
                drawEvenText(fitOneLineEven(counts, maxWidth: innerW), into: &buf, bufW: w, bufH: h, x: 16, y: y, brightness: 140)
            }
            Self.applyVerticalClipAndDim(&buf, width: w, height: h, pageY: 35, clipTop: clipTop, clipBottom: clipBottom, dim: dim)
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: w, height: h)
        }
    }

    // MARK: - 4. Navigation Turn Badge (56x56) + Heading-Up Schematic (264x144)

    /// Exact 1:1 port of `NavigationCard.ts` `quantizeNavigationSchematicView` (`STEP_QUANTUM_M`
    /// = walking 12 m / cycling 25 m / driving 50 m; `HEADING_QUANTUM_DEG` = 10°; `SCHEMATIC_SNAP_M` = 30 m)
    /// so ordinary 1 Hz GPS fixes reuse bit-identical schematic pixels while firmware text updates live.
    static func quantizeNavigationSchematic(
        mode: String,
        geometry: [(lat: Double, lon: Double)],
        position: (lat: Double, lon: Double)?,
        heading: Double?,
        speedMps: Double?,
        progressM: Double?,
        maneuverAlongM: Double?
    ) -> (
        position: (lat: Double, lon: Double)?,
        heading: Double?,
        speedMps: Double?,
        progressM: Double?,
        maneuverAlongM: Double?,
        cacheKey: String
    ) {
        let quantumM: Double = (mode == "driving") ? 50.0 : (mode == "cycling" ? 25.0 : 12.0)
        let headingQuantumDeg = 10.0
        let snapThresholdM = 30.0
        let earthR = 6_371_000.0

        var qPos = position
        var qProgress = progressM
        var posKey = "none"

        if geometry.count >= 2, let pos = position {
            let origin = geometry[0]
            let lat0 = origin.lat * .pi / 180.0
            let cosLat = cos(lat0) == 0 ? 1.0 : cos(lat0)
            func toLocal(_ p: (lat: Double, lon: Double)) -> (x: Double, y: Double) {
                (
                    x: (p.lon - origin.lon) * .pi / 180.0 * earthR * cosLat,
                    y: (p.lat - origin.lat) * .pi / 180.0 * earthR
                )
            }
            func fromLocal(_ xy: (x: Double, y: Double)) -> (lat: Double, lon: Double) {
                (
                    lat: origin.lat + (xy.y / earthR) * 180.0 / .pi,
                    lon: origin.lon + (xy.x / (earthR * cosLat)) * 180.0 / .pi
                )
            }

            let pts = geometry.map(toLocal)
            var along: [Double] = [0]
            for i in 1..<pts.count {
                along.append(along[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
            }
            let totalM = along.last ?? 0
            if totalM > 0.5 {
                let fixXY = toLocal(pos)
                var bestCross = Double.infinity
                var bestAlong = 0.0
                for i in 0..<(pts.count - 1) {
                    let a = pts[i], b = pts[i + 1]
                    let dx = b.x - a.x, dy = b.y - a.y
                    let lenSq = dx * dx + dy * dy
                    let t = lenSq > 0 ? max(0.0, min(1.0, ((fixXY.x - a.x) * dx + (fixXY.y - a.y) * dy) / lenSq)) : 0.0
                    let px = a.x + dx * t, py = a.y + dy * t
                    let cross = hypot(fixXY.x - px, fixXY.y - py)
                    if cross < bestCross {
                        bestCross = cross
                        bestAlong = along[i] + (along[i + 1] - along[i]) * t
                    }
                }
                if bestCross <= snapThresholdM {
                    let sourceAlong: Double = {
                        if let pm = progressM, pm.isFinite {
                            return max(0.0, min(totalM, pm))
                        }
                        return bestAlong
                    }()
                    let snappedAlong = min(totalM, (sourceAlong / quantumM).rounded() * quantumM)
                    qProgress = snappedAlong
                    var stationXY = pts.last!
                    if snappedAlong <= 0 {
                        stationXY = pts[0]
                    } else {
                        for i in 1..<pts.count where along[i] >= snappedAlong {
                            let segLen = along[i] - along[i - 1]
                            let ratio = segLen > 0 ? (snappedAlong - along[i - 1]) / segLen : 0
                            stationXY = (
                                x: pts[i - 1].x + (pts[i].x - pts[i - 1].x) * ratio,
                                y: pts[i - 1].y + (pts[i].y - pts[i - 1].y) * ratio
                            )
                            break
                        }
                    }
                    qPos = fromLocal(stationXY)
                    posKey = "on:\(Int(snappedAlong.rounded()))"
                } else {
                    let gx = (fixXY.x / quantumM).rounded() * quantumM
                    let gy = (fixXY.y / quantumM).rounded() * quantumM
                    qPos = fromLocal((gx, gy))
                    posKey = "off:\(Int(gx.rounded())),\(Int(gy.rounded()))"
                }
            }
        }

        let qHeading: Double? = {
            guard let h = heading, h.isFinite, h >= 0 else { return nil }
            let snapped = ((h / headingQuantumDeg).rounded() * headingQuantumDeg).truncatingRemainder(dividingBy: 360.0)
            return snapped < 0 ? snapped + 360.0 : snapped
        }()
        let qSpeed: Double? = speedMps.map { $0 >= 0.5 ? 1.5 : 0.0 }
        let qManAlong: Double? = maneuverAlongM.map { $0.rounded() }

        let geomSig: String = {
            guard let first = geometry.first, let last = geometry.last else { return "empty" }
            let mid = geometry[geometry.count / 2]
            return "\(geometry.count):\(Int((first.lat * 1e5).rounded())),\(Int((first.lon * 1e5).rounded()))|\(Int((mid.lat * 1e5).rounded())),\(Int((mid.lon * 1e5).rounded()))|\(Int((last.lat * 1e5).rounded())),\(Int((last.lon * 1e5).rounded()))"
        }()
        let hKey = qHeading.map { "\(Int($0.rounded()))" } ?? "nil"
        let sKey = qSpeed.map { $0 >= 0.5 ? "m" : "s" } ?? "n"
        let mKey = qManAlong.map { "\(Int($0.rounded()))" } ?? "nil"
        let key = "\(mode)|\(geomSig)|\(posKey)|h=\(hKey)|s=\(sKey)|m=\(mKey)"
        return (qPos, qHeading, qSpeed, qProgress, qManAlong, key)
    }

    func renderNavigationTiles(
        maneuver: String,
        mode: String,
        geometry: [(lat: Double, lon: Double)],
        position: (lat: Double, lon: Double)?,
        heading: Double?,
        speedMps: Double?,
        progressM: Double?,
        maneuverAlongM: Double?,
        maneuverLabel: String?,
        clipTop: Int? = nil,
        clipBottom: Int? = nil,
        dim: Bool = false,
        quantize: Bool = true
    ) -> (turnBadge: Data, schematic: Data) {
        let badgeKey = "navb|\(maneuver)|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
        let turnBadge = cached(badgeKey) {
            let bw = 56
            let bh = 56
            var buf = [UInt8](repeating: 0, count: bw * bh)
            withTopDownContext(width: bw, height: bh, into: &buf) { ctx in
                // 4 corner targeting brackets
                ctx.setStrokeColor(gray: CGFloat(Self.chrome) / 255.0, alpha: 1.0)
                ctx.setLineWidth(2)
                ctx.setLineCap(.square)
                let pad: CGFloat = 2
                let arm: CGFloat = 10
                let w = CGFloat(bw)
                let h = CGFloat(bh)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: pad, y: pad + arm))
                ctx.addLine(to: CGPoint(x: pad, y: pad))
                ctx.addLine(to: CGPoint(x: pad + arm, y: pad))
                ctx.move(to: CGPoint(x: w - pad - arm, y: pad))
                ctx.addLine(to: CGPoint(x: w - pad, y: pad))
                ctx.addLine(to: CGPoint(x: w - pad, y: pad + arm))
                ctx.move(to: CGPoint(x: pad, y: h - pad - arm))
                ctx.addLine(to: CGPoint(x: pad, y: h - pad))
                ctx.addLine(to: CGPoint(x: pad + arm, y: h - pad))
                ctx.move(to: CGPoint(x: w - pad - arm, y: h - pad))
                ctx.addLine(to: CGPoint(x: w - pad, y: h - pad))
                ctx.addLine(to: CGPoint(x: w - pad, y: h - pad - arm))
                ctx.strokePath()

                // Maneuver vector (exact 1:1 port of HudCanvasRenderer.ts drawNavigationTurnBadge & drawManeuver)
                ctx.setStrokeColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
                ctx.setFillColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                let cx = w / 2
                let cy = h / 2
                switch maneuver {
                case "arrive":
                    ctx.setLineWidth(3.5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: cx, y: cy - 14))
                    ctx.addLine(to: CGPoint(x: cx + 14, y: cy))
                    ctx.addLine(to: CGPoint(x: cx, y: cy + 14))
                    ctx.addLine(to: CGPoint(x: cx - 14, y: cy))
                    ctx.closePath()
                    ctx.strokePath()
                    ctx.fillEllipse(in: CGRect(x: cx - 3.5, y: cy - 3.5, width: 7, height: 7))
                case "slight_right", "slight_left":
                    ctx.saveGState()
                    ctx.translateBy(x: cx, y: cy + 2)
                    if maneuver == "slight_left" { ctx.scaleBy(x: -1, y: 1) }
                    ctx.setLineWidth(4.5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: -6, y: 17))
                    ctx.addLine(to: CGPoint(x: -6, y: 2))
                    ctx.addLine(to: CGPoint(x: 10, y: -14))
                    ctx.strokePath()
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: 2, y: -16))
                    ctx.addLine(to: CGPoint(x: 14, y: -18))
                    ctx.addLine(to: CGPoint(x: 12, y: -6))
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.restoreGState()
                case "turn_right", "turn_left":
                    ctx.saveGState()
                    ctx.translateBy(x: cx, y: cy + 2)
                    ctx.scaleBy(x: maneuver == "turn_left" ? -0.66 : 0.66, y: 0.66)
                    ctx.setLineWidth(5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: 0, y: 25))
                    ctx.addLine(to: CGPoint(x: 0, y: -8))
                    ctx.addQuadCurve(to: CGPoint(x: 13, y: -21), control: CGPoint(x: 0, y: -21))
                    ctx.addLine(to: CGPoint(x: 23, y: -21))
                    ctx.strokePath()
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: 18, y: -30))
                    ctx.addLine(to: CGPoint(x: 29, y: -21))
                    ctx.addLine(to: CGPoint(x: 18, y: -12))
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.restoreGState()
                case "u_turn":
                    ctx.saveGState()
                    ctx.translateBy(x: cx, y: cy + 2)
                    ctx.scaleBy(x: 0.66, y: 0.66)
                    ctx.setLineWidth(5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: 16, y: 24))
                    ctx.addLine(to: CGPoint(x: 16, y: -7))
                    ctx.addQuadCurve(to: CGPoint(x: 0, y: -25), control: CGPoint(x: 16, y: -25))
                    ctx.addQuadCurve(to: CGPoint(x: -16, y: -7), control: CGPoint(x: -16, y: -25))
                    ctx.strokePath()
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: -25, y: -12))
                    ctx.addLine(to: CGPoint(x: -16, y: -1))
                    ctx.addLine(to: CGPoint(x: -7, y: -12))
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.restoreGState()
                default:
                    ctx.saveGState()
                    ctx.translateBy(x: cx, y: cy + 2)
                    ctx.scaleBy(x: 0.66, y: 0.66)
                    ctx.setLineWidth(5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: 0, y: 25))
                    ctx.addLine(to: CGPoint(x: 0, y: -18))
                    ctx.strokePath()
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: -12, y: -12))
                    ctx.addLine(to: CGPoint(x: 0, y: -27))
                    ctx.addLine(to: CGPoint(x: 12, y: -12))
                    ctx.closePath()
                    ctx.fillPath()
                    ctx.restoreGState()
                }
            }
            Self.applyVerticalClipAndDim(&buf, width: bw, height: bh, pageY: 38, clipTop: clipTop, clipBottom: clipBottom, dim: dim)
            return G2BMP4Encoder.encodeGray8Pixels(buf, width: bw, height: bh)
        }

        let sw = 264
        let sh = 144
        let schematic: Data
        if quantize {
            let q = Self.quantizeNavigationSchematic(
                mode: mode,
                geometry: geometry,
                position: position,
                heading: heading,
                speedMps: speedMps,
                progressM: progressM,
                maneuverAlongM: maneuverAlongM
            )
            let mapKey = "navm|\(q.cacheKey)|\(maneuverLabel ?? "")|\(clipTop ?? -1)|\(clipBottom ?? -1)|\(dim)"
            schematic = cached(mapKey) {
                var mapBuf = [UInt8](repeating: 0, count: sw * sh)
                if geometry.count >= 2 {
                    drawRouteSchematic(
                        into: &mapBuf, width: sw, height: sh,
                        mode: mode, geometry: geometry,
                        position: q.position, heading: q.heading, speedMps: q.speedMps,
                        progressM: q.progressM, maneuverAlongM: q.maneuverAlongM,
                        maneuverLabel: maneuverLabel
                    )
                }
                Self.applyVerticalClipAndDim(&mapBuf, width: sw, height: sh, pageY: 56, clipTop: clipTop, clipBottom: clipBottom, dim: dim)
                return G2BMP4Encoder.encodeGray8Pixels(mapBuf, width: sw, height: sh)
            }
        } else {
            var mapBuf = [UInt8](repeating: 0, count: sw * sh)
            if geometry.count >= 2 {
                drawRouteSchematic(
                    into: &mapBuf, width: sw, height: sh,
                    mode: mode, geometry: geometry,
                    position: position, heading: heading, speedMps: speedMps,
                    progressM: progressM, maneuverAlongM: maneuverAlongM,
                    maneuverLabel: maneuverLabel
                )
            }
            Self.applyVerticalClipAndDim(&mapBuf, width: sw, height: sh, pageY: 56, clipTop: clipTop, clipBottom: clipBottom, dim: dim)
            schematic = G2BMP4Encoder.encodeGray8Pixels(mapBuf, width: sw, height: sh) ?? Data()
        }
        return (turnBadge, schematic)
    }

    private func drawRouteSchematic(
        into buf: inout [UInt8],
        width: Int,
        height: Int,
        mode: String,
        geometry: [(lat: Double, lon: Double)],
        position: (lat: Double, lon: Double)?,
        heading: Double?,
        speedMps: Double?,
        progressM: Double?,
        maneuverAlongM: Double?,
        maneuverLabel: String?
    ) {
        let origin = position ?? geometry[0]
        let lat0 = origin.lat * .pi / 180.0
        let earthR = 6_371_000.0
        func toXY(_ p: (lat: Double, lon: Double)) -> (x: Double, y: Double) {
            let x = (p.lon - origin.lon) * .pi / 180.0 * earthR * cos(lat0)
            let y = (p.lat - origin.lat) * .pi / 180.0 * earthR
            return (x, y)
        }
        let pts = geometry.map(toXY)
        var along: [Double] = [0]
        for i in 1..<pts.count {
            along.append(along[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
        }
        let total = along.last ?? 0
        guard total > 0.5 else { return }

        func pointAlong(_ m: Double) -> (x: Double, y: Double) {
            if m <= 0 { return pts[0] }
            for i in 1..<pts.count where along[i] >= m {
                let len = along[i] - along[i - 1]
                let t = len > 0 ? (m - along[i - 1]) / len : 0
                return (pts[i - 1].x + (pts[i].x - pts[i - 1].x) * t, pts[i - 1].y + (pts[i].y - pts[i - 1].y) * t)
            }
            return pts.last!
        }

        // Snap to route
        var bestSeg = 0
        var bestPt = pts[0]
        var bestAlong = 0.0
        var bestCross = Double.infinity
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let lsq = dx * dx + dy * dy
            let t = lsq > 0 ? max(0, min(1, (-a.x * dx - a.y * dy) / lsq)) : 0
            let px = a.x + dx * t, py = a.y + dy * t
            let c = hypot(px, py)
            if c < bestCross {
                bestCross = c
                bestSeg = i
                bestPt = (px, py)
                bestAlong = along[i] + (along[i + 1] - along[i]) * t
            }
        }
        let offRoute = bestCross > 30.0
        let anchorWorld = offRoute ? (0.0, 0.0) : bestPt
        let alongM = progressM ?? bestAlong

        let hDeg: Double = {
            if let h = heading, h >= 0, (speedMps ?? 1.0) >= 0.5 {
                return h.truncatingRemainder(dividingBy: 360)
            }
            let ahead = min(total, alongM + 12.0)
            let from = ahead - alongM < 1 ? pointAlong(max(0, total - 12.0)) : bestPt
            let to = ahead - alongM < 1 ? pts.last! : pointAlong(ahead)
            let deg = atan2(to.x - from.x, to.y - from.y) * 180.0 / .pi
            return (deg + 360.0).truncatingRemainder(dividingBy: 360.0)
        }()
        let hRad = hDeg * .pi / 180.0
        let cosH = cos(hRad), sinH = sin(hRad)
        func rotate(_ p: (x: Double, y: Double)) -> (x: Double, y: Double) {
            let e = p.x - anchorWorld.0
            let n = p.y - anchorWorld.1
            return (e * cosH - n * sinH, e * sinH + n * cosH)
        }

        let anchorX = Double(width) * 0.5
        let anchorY = Double(height) * 0.8
        let forwardPx = anchorY - 28.0
        let backPx = Double(height) - anchorY - 6.0
        let sidePx = Double(width) / 2.0 - 16.0
        let span: (min: Double, max: Double) = mode == "driving" ? (150, 2000) : (mode == "cycling" ? (100, 900) : (60, 500))
        var mpp = span.min / forwardPx
        let mAlong = maneuverAlongM.map { max(0, min(total, $0)) }
        if let ma = mAlong {
            let toM = max(0, ma - alongM)
            let beyond = min(total, ma + max(15, min(120, toM * 0.3)))
            for m in [ma, beyond] {
                let loc = rotate(pointAlong(m))
                if loc.y > 0 { mpp = max(mpp, loc.y / forwardPx) }
                else { mpp = max(mpp, -loc.y / backPx) }
                mpp = max(mpp, abs(loc.x) / sidePx)
            }
        }
        mpp = pow(2.0, (log2(max(span.min / forwardPx, min(span.max / forwardPx, mpp))) * 4.0).rounded() / 4.0)

        func toScreen(_ p: (x: Double, y: Double)) -> CGPoint {
            let loc = rotate(p)
            return CGPoint(x: anchorX + loc.x / mpp, y: anchorY - loc.y / mpp)
        }

        let travelled = (Array(pts.prefix(bestSeg + 1)) + [bestPt]).map(toScreen)
        let remaining = ([bestPt] + Array(pts.dropFirst(bestSeg + 1))).map(toScreen)

        var manPt: CGPoint?
        var manExitSide: String = "ahead" // "left" | "right" | "ahead"
        var stubs: [(CGPoint, CGPoint)] = []
        if let ma = mAlong, ma >= alongM - 1 {
            let c = pointAlong(ma)
            let cp = toScreen(c)
            let bp = toScreen(pointAlong(ma - 10))
            let ap = toScreen(pointAlong(ma + 10))
            manPt = cp
            let inLen = hypot(Double(cp.x - bp.x), Double(cp.y - bp.y))
            let outLen = hypot(Double(ap.x - cp.x), Double(ap.y - cp.y))
            if inLen > 0.5 && outLen > 0.5 && ma < total - 1 {
                let ix = Double(cp.x - bp.x) / inLen, iy = Double(cp.y - bp.y) / inLen
                let ox = Double(ap.x - cp.x) / outLen, oy = Double(ap.y - cp.y) / outLen
                let straight = ix * ox + iy * oy
                if straight < 0.97 {
                    manExitSide = (ix * oy - iy * ox) > 0 ? "right" : "left"
                    stubs.append((cp, CGPoint(x: Double(cp.x) + ix * 22, y: Double(cp.y) + iy * 22)))
                    stubs.append((cp, CGPoint(x: Double(cp.x) - ox * 22, y: Double(cp.y) - oy * 22)))
                }
            }
        }
        let destPt: CGPoint? = {
            guard let last = pts.last else { return nil }
            let dp = toScreen(last)
            return (dp.x >= 4 && dp.x <= CGFloat(width - 4) && dp.y >= 4 && dp.y <= CGFloat(height - 4)) ? dp : nil
        }()

        withTopDownContext(width: width, height: height, into: &buf) { ctx in
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            func trace(_ list: [CGPoint], grayLevel: UInt8, lw: CGFloat) {
                guard let first = list.first else { return }
                ctx.setStrokeColor(gray: CGFloat(grayLevel) / 255.0, alpha: 1.0)
                ctx.setLineWidth(lw)
                ctx.beginPath()
                ctx.move(to: first)
                for p in list.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }
            trace(travelled, grayLevel: Self.quiet, lw: 2)
            for (a, b) in stubs { trace([a, b], grayLevel: Self.chrome, lw: 3) }
            if offRoute {
                ctx.saveGState()
                ctx.setLineDash(phase: 0, lengths: [4, 5])
                trace([CGPoint(x: anchorX, y: anchorY), toScreen(bestPt)], grayLevel: Self.chrome, lw: 2)
                ctx.restoreGState()
            }
            trace(remaining, grayLevel: Self.bright, lw: 8)

            if let dp = destPt {
                ctx.setFillColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
                ctx.fill(CGRect(x: dp.x - 6, y: dp.y - 6, width: 12, height: 12))
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                ctx.fill(CGRect(x: dp.x - 2, y: dp.y - 2, width: 4, height: 4))
            }

            if let mp = manPt {
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                ctx.fillEllipse(in: CGRect(x: mp.x - 8, y: mp.y - 8, width: 16, height: 16))
                ctx.setStrokeColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
                ctx.setLineWidth(2.5)
                ctx.strokeEllipse(in: CGRect(x: mp.x - 7, y: mp.y - 7, width: 14, height: 14))
                ctx.setFillColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
                ctx.fillEllipse(in: CGRect(x: mp.x - 3, y: mp.y - 3, width: 6, height: 6))
            }

            // Black-outlined bright "you" chevron pointing up
            ctx.beginPath()
            ctx.move(to: CGPoint(x: anchorX, y: anchorY - 14))
            ctx.addLine(to: CGPoint(x: anchorX + 10, y: anchorY + 9))
            ctx.addLine(to: CGPoint(x: anchorX, y: anchorY + 4))
            ctx.addLine(to: CGPoint(x: anchorX - 10, y: anchorY + 9))
            ctx.closePath()
            ctx.setStrokeColor(gray: 0.0, alpha: 1.0)
            ctx.setLineWidth(5)
            ctx.strokePath()
            ctx.setFillColor(gray: CGFloat(Self.bright) / 255.0, alpha: 1.0)
            ctx.fillPath()
        }

        if let mp = manPt, let lbl = maneuverLabel?.trimmingCharacters(in: .whitespaces), !lbl.isEmpty {
            let maxW = Double(width - 16)
            let sideRoom: Double = {
                if manExitSide == "right" { return max(64.0, Double(mp.x) - 20.0) }
                if manExitSide == "left" { return max(64.0, Double(width) - Double(mp.x) - 20.0) }
                return maxW
            }()
            let fitted = fitOneLineEven(lbl, maxWidth: min(maxW, sideRoom))
            let lw = evenTextWidth(fitted)
            var lx: Double = {
                if manExitSide == "right" { return Double(mp.x) - 14.0 - lw }
                if manExitSide == "left" { return Double(mp.x) + 14.0 }
                return Double(mp.x) - lw / 2.0
            }()
            lx = max(6.0, min(Double(width) - 6.0 - lw, lx))
            let ly = max(10.0, min(Double(height) - 20.0, Double(mp.y) - 18.0))
            // Black backing plate (`HudCanvasRenderer.ts:1936-1937`) so the bright route line never slices letters.
            let px0 = max(0, Int(floor(lx - 3.0)))
            let py0 = max(0, Int(floor(ly - 1.0)))
            let px1 = min(width, Int(ceil(lx + lw + 3.0)))
            let py1 = min(height, Int(ceil(ly + evenLineHeight() + 1.0)))
            for py in py0..<py1 {
                for px in px0..<px1 {
                    buf[py * width + px] = 0
                }
            }
            drawEvenText(fitted, into: &buf, bufW: width, bufH: height, x: lx, y: ly, brightness: Self.bright)
        }
    }
}
