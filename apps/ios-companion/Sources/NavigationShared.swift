import Foundation
import CoreLocation

/// protocol.py NavigationCoordinate / core/navigation.py NavigationPoint.
struct NavPoint: Equatable, Hashable, Codable {
    let latitude: Double
    let longitude: Double

    init(_ latitude: Double, _ longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ c: CLLocationCoordinate2D) { self.init(c.latitude, c.longitude) }

    /// Short-distance approximation in meters, matching `map_image.py` `map_move_meters`.
    func meters(to other: NavPoint) -> Double {
        let meanLat = ((latitude + other.latitude) / 2.0) * .pi / 180.0
        let dx = (other.longitude - longitude) * .pi / 180.0 * cos(meanLat)
        let dy = (other.latitude - latitude) * .pi / 180.0
        return hypot(dx, dy) * 6_371_000.0
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var wire: [String: Any] { ["latitude": latitude, "longitude": longitude] }

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

/// One place the wearer saved in JOAT Brain (or migrated once from Even Hub).
struct SavedPlace: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let name: String
    let address: String?
    let latitude: Double?
    let longitude: Double?

    init(id: String, name: String, address: String?, latitude: Double?, longitude: Double?) {
        self.id = id
        self.name = name
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
    }

    var point: NavPoint? {
        guard let latitude, let longitude else { return nil }
        let p = NavPoint(latitude, longitude)
        return p.isValid ? p : nil
    }
}

/// Cross-process App Group & Darwin notification constants shared between
/// `JOATBrain` (`com.joat.brain`) and `JOATShareExtension` (`com.joat.brain.share`).
enum SharedNavConfig {
    static let appGroupId = "group.com.joat.brain"
    static let placesKey = "joat.navigation.places.v1"
    static let preferredModeKey = "joat.navigation.preferredMode"
    static let pendingCommandKey = "joat.navigation.pendingCommand.v1"
    static let commandAckKey = "joat.navigation.commandAck.v1"
    static let placesChangedDarwinName = "com.joat.brain.navigation.changed"
    static let commandDarwinName = "com.joat.brain.navigation.command"
    static let commandAckDarwinName = "com.joat.brain.navigation.ack"
    static let maxCommandAgeSeconds: TimeInterval = 60
}

struct PendingNavCommand: Codable, Equatable {
    enum Action: String, Codable, Equatable {
        case startOnGlasses = "start_on_glasses"
        case previewInApp = "preview_in_app"
    }

    let id: String
    let createdAt: Date
    let action: Action
    let label: String
    let address: String
    let point: NavPoint?
    let rawQuery: String
    let mode: String
    let alsoSavePlaceName: String?

    func isExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) > SharedNavConfig.maxCommandAgeSeconds
    }
}

struct NavCommandAck: Codable, Equatable {
    let commandId: String
    let startedOnGlasses: Bool
    let message: String
    let acknowledgedAt: Date
}

extension Notification.Name {
    static let joatNavigationOpenUI = Notification.Name("joat.navigation.openUI")
    static let joatNavigationConsumeInbox = Notification.Name("joat.navigation.consumeInbox")
}

struct ParsedSharedLocation: Equatable {
    enum Intent: Equatable {
        case navigate(mode: String?)
        case savePlace
        case openInbox
    }

    let intent: Intent
    let label: String?
    let address: String?
    let point: NavPoint?
    let rawQuery: String
}

/// Pure-Foundation / CoreLocation address, map URL, `geo:` / `geo-navigation:`,
/// `joatbrain://` deep-link, and RFC 6350 vCard parser usable inside both
/// `JOATBrain` and the `< 25 MB` `JOATShareExtension`.
enum SharedAddressParser {
    private static let validModes: Set<String> = ["walking", "cycling", "driving"]

    static func parse(url: URL) -> ParsedSharedLocation? {
        guard let rawScheme = url.scheme?.lowercased() else { return nil }
        switch rawScheme {
        case "geo":
            return parseGeoURI(url)
        case "geo-navigation":
            return parseGeoNavigationURI(url)
        case "joatbrain":
            return parseJoatBrainURL(url)
        case "http", "https":
            return parseWebMapURL(url)
        default:
            return nil
        }
    }

    static func parse(vCardData: Data) -> ParsedSharedLocation? {
        let rawText = String(data: vCardData, encoding: .utf8)
            ?? String(data: vCardData, encoding: .isoLatin1)
        guard let rawText, rawText.range(of: "BEGIN:VCARD", options: .caseInsensitive) != nil else {
            return nil
        }

        // Unfold RFC 6350 folded lines (CRLF/LF followed by space or horizontal tab).
        let normalizedNewlines = rawText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var unfoldedLines: [String] = []
        for line in normalizedNewlines.components(separatedBy: "\n") {
            if let first = line.first, (first == " " || first == "\t"), !unfoldedLines.isEmpty {
                unfoldedLines[unfoldedLines.count - 1] += String(line.dropFirst())
            } else {
                unfoldedLines.append(line)
            }
        }

        var fnLabel: String?
        var orgLabel: String?
        var formattedAddress: String?
        var geoPoint: NavPoint?

        for line in unfoldedLines {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let propAndParams = String(line[..<colonIdx])
            let rawValue = String(line[line.index(after: colonIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawValue.isEmpty else { continue }

            let paramParts = propAndParams.split(separator: ";").map(String.init)
            guard let firstPart = paramParts.first else { continue }
            // Strip optional vCard group prefix such as "item1.ADR" -> "ADR"
            let propName = (firstPart.split(separator: ".").last.map(String.init) ?? firstPart).uppercased()

            switch propName {
            case "FN":
                if fnLabel == nil {
                    let clean = unescapeVCardComponent(rawValue)
                    if !clean.isEmpty { fnLabel = clean }
                }
            case "ORG":
                if orgLabel == nil {
                    let primaryOrg = splitUnescapedSemicolons(rawValue)
                        .map(unescapeVCardComponent)
                        .first(where: { !$0.isEmpty })
                    if let primaryOrg { orgLabel = primaryOrg }
                }
            case "ADR":
                if formattedAddress == nil {
                    let fields = splitUnescapedSemicolons(rawValue).map(unescapeVCardComponent)
                    // RFC 6350 ADR: PO Box (0); Extended (1); Street (2); Locality (3); Region (4); PostalCode (5); Country (6)
                    let relevant = Array(fields.dropFirst()).filter { !$0.isEmpty }
                    let fallbackAll = fields.filter { !$0.isEmpty }
                    let chosen = relevant.isEmpty ? fallbackAll : relevant
                    if !chosen.isEmpty {
                        formattedAddress = chosen.joined(separator: ", ")
                    }
                }
            case "GEO":
                if geoPoint == nil {
                    var cleanedGeo = rawValue
                    if cleanedGeo.lowercased().hasPrefix("geo:") {
                        cleanedGeo = String(cleanedGeo.dropFirst(4))
                    }
                    geoPoint = parseCoordinatePair(cleanedGeo, treatZeroZeroAsNil: true)
                }
            default:
                break
            }
        }

        let label = fnLabel ?? orgLabel
        guard formattedAddress != nil || geoPoint != nil else { return nil }
        let query = formattedAddress ?? label ?? (geoPoint.map { "\($0.latitude),\($0.longitude)" } ?? "")
        return ParsedSharedLocation(
            intent: .navigate(mode: nil),
            label: label,
            address: formattedAddress,
            point: geoPoint,
            rawQuery: query
        )
    }

    static func parse(plainText: String) -> ParsedSharedLocation? {
        let trimmed = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let directURL = URL(string: trimmed),
           let scheme = directURL.scheme?.lowercased(),
           ["geo", "geo-navigation", "joatbrain", "http", "https"].contains(scheme),
           let parsed = parse(url: directURL) {
            return parsed
        }

        if let coord = parseCoordinatePair(trimmed, treatZeroZeroAsNil: true) {
            let query = "\(coord.latitude),\(coord.longitude)"
            return ParsedSharedLocation(
                intent: .navigate(mode: nil),
                label: nil,
                address: nil,
                point: coord,
                rawQuery: query
            )
        }

        let types = NSTextCheckingResult.CheckingType.address.rawValue
            | NSTextCheckingResult.CheckingType.link.rawValue
        if let detector = try? NSDataDetector(types: types) {
            let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            let matches = detector.matches(in: trimmed, options: [], range: nsRange)
            for match in matches {
                if match.resultType == .link, let url = match.url, let parsed = parse(url: url) {
                    return parsed
                }
            }
            for match in matches where match.resultType == .address {
                if let swiftRange = Range(match.range, in: trimmed) {
                    let extracted = String(trimmed[swiftRange])
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .joined(separator: ", ")
                    if !extracted.isEmpty {
                        return ParsedSharedLocation(
                            intent: .navigate(mode: nil),
                            label: nil,
                            address: extracted,
                            point: nil,
                            rawQuery: extracted
                        )
                    }
                }
            }
        }

        return nil
    }

    // MARK: - Scheme Parsers

    private static func parseGeoURI(_ url: URL) -> ParsedSharedLocation? {
        let raw = url.absoluteString
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let afterScheme = String(raw[raw.index(after: colon)...])
        let parts = afterScheme.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let coordAndParams = String(parts[0])
        let queryString = parts.count > 1 ? String(parts[1]) : nil

        let coordPart = coordAndParams.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
        let qParams = parseFormQueryItems(queryString)
        let qValue = nonEmpty(qParams["q"])

        // Review Focus #5: geo:0,0?q=<address> MUST NOT route to Null Island (0, 0).
        var point = parseCoordinatePair(coordPart, treatZeroZeroAsNil: true)
        var label: String? = nil
        var address: String? = nil

        if let qValue {
            // Support Android's geo:0,0?q=lat,lon(Label) as well as geo:lat,lon?q=Label and geo:0,0?q=Address
            if let parenStart = qValue.firstIndex(of: "("),
               qValue.hasSuffix(")"),
               let embeddedCoord = parseCoordinatePair(String(qValue[..<parenStart]), treatZeroZeroAsNil: true) {
                if point == nil { point = embeddedCoord }
                let inside = String(qValue[qValue.index(after: parenStart)..<qValue.index(before: qValue.endIndex)])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !inside.isEmpty { label = inside }
            } else if let qCoord = parseCoordinatePair(qValue, treatZeroZeroAsNil: true) {
                if point == nil { point = qCoord }
            } else if point != nil {
                label = qValue
            } else {
                address = qValue
            }
        }

        guard point != nil || qValue != nil else { return nil }
        let rawQuery = qValue ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
        return ParsedSharedLocation(
            intent: .navigate(mode: normalizeOptionalMode(qParams["mode"])),
            label: label,
            address: address,
            point: point,
            rawQuery: rawQuery
        )
    }

    private static func parseGeoNavigationURI(_ url: URL) -> ParsedSharedLocation? {
        let params = queryDictionary(for: url)
        let mode = normalizeOptionalMode(params["mode"] ?? params["transporttype"] ?? params["dirflg"])

        let destRaw = nonEmpty(params["destination"]) ?? nonEmpty(params["daddr"])
        let coordRaw = nonEmpty(params["coordinate"]) ?? nonEmpty(params["ll"])
        let addressParam = nonEmpty(params["address"])
        let labelParam = nonEmpty(params["name"]) ?? nonEmpty(params["label"]) ?? nonEmpty(params["q"])

        var point: NavPoint? = nil
        var address = addressParam

        if let coordRaw, let parsed = parseCoordinatePair(coordRaw, treatZeroZeroAsNil: true) {
            point = parsed
        }
        if let destRaw {
            if let parsed = parseCoordinatePair(destRaw, treatZeroZeroAsNil: true) {
                if point == nil { point = parsed }
            } else if address == nil {
                address = destRaw
            }
        }

        guard point != nil || address != nil || labelParam != nil else { return nil }
        let rawQuery = address ?? labelParam ?? destRaw ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
        return ParsedSharedLocation(
            intent: .navigate(mode: mode),
            label: labelParam,
            address: address,
            point: point,
            rawQuery: rawQuery
        )
    }

    private static func parseJoatBrainURL(_ url: URL) -> ParsedSharedLocation? {
        let host = url.host?.lowercased() ?? ""
        // Never claim joatbrain://oauth/* callbacks (owned exclusively by MCPOAuthCoordinator).
        if host == "oauth" { return nil }

        let params = queryDictionary(for: url)

        switch host {
        case "navigation":
            let lowerPath = url.path.lowercased()
            if lowerPath.isEmpty || lowerPath == "/" || lowerPath == "/inbox" {
                return ParsedSharedLocation(
                    intent: .openInbox,
                    label: nil,
                    address: nil,
                    point: nil,
                    rawQuery: ""
                )
            }
            return nil

        case "navigate":
            let point = extractLatLon(from: params)
            let label = nonEmpty(params["label"]) ?? nonEmpty(params["name"])
            let address = nonEmpty(params["address"])
            let q = nonEmpty(params["q"]) ?? nonEmpty(params["query"]) ?? nonEmpty(params["destination"])
            let mode = normalizeOptionalMode(params["mode"])
            guard point != nil || q != nil || address != nil || label != nil else { return nil }
            let rawQuery = q ?? address ?? label ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
            return ParsedSharedLocation(
                intent: .navigate(mode: mode),
                label: label,
                address: address ?? q,
                point: point,
                rawQuery: rawQuery
            )

        case "place":
            let point = extractLatLon(from: params)
            let label = nonEmpty(params["name"]) ?? nonEmpty(params["label"])
            let address = nonEmpty(params["address"]) ?? nonEmpty(params["q"])
            guard point != nil || address != nil || label != nil else { return nil }
            let rawQuery = address ?? label ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
            return ParsedSharedLocation(
                intent: .savePlace,
                label: label,
                address: address,
                point: point,
                rawQuery: rawQuery
            )

        default:
            return nil
        }
    }

    private static func parseWebMapURL(_ url: URL) -> ParsedSharedLocation? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path
        let isAppleMaps = host == "maps.apple.com" || host == "maps.apple" || host.hasSuffix(".maps.apple.com")
        let isGoogleMaps = host.contains("maps.google.")
            || ((host == "google.com" || host.hasPrefix("www.google.")) && path.lowercased().hasPrefix("/maps"))
        guard isAppleMaps || isGoogleMaps else { return nil }

        let params = queryDictionary(for: url)
        if isAppleMaps {
            return parseAppleMapsURL(params: params)
        } else {
            return parseGoogleMapsURL(url: url, params: params)
        }
    }

    private static func parseAppleMapsURL(params: [String: String]) -> ParsedSharedLocation? {
        var point = extractLatLon(from: params)
        var address = nonEmpty(params["address"])
        var label = nonEmpty(params["q"]) ?? nonEmpty(params["name"])

        if let daddr = nonEmpty(params["daddr"]) {
            if let coord = parseCoordinatePair(daddr, treatZeroZeroAsNil: true) {
                if point == nil { point = coord }
            } else if address == nil {
                address = daddr
            }
        }
        if let qVal = label, let coord = parseCoordinatePair(qVal, treatZeroZeroAsNil: true) {
            if point == nil { point = coord }
            label = nil
        }

        let mode = normalizeOptionalMode(params["dirflg"])
        guard point != nil || address != nil || label != nil else { return nil }
        let rawQuery = address ?? label ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
        return ParsedSharedLocation(
            intent: .navigate(mode: mode),
            label: label,
            address: address,
            point: point,
            rawQuery: rawQuery
        )
    }

    private static func parseGoogleMapsURL(url: URL, params: [String: String]) -> ParsedSharedLocation? {
        var point = extractLatLon(from: params)
        var label: String? = nil
        var address: String? = nil

        // Decode raw percent-encoded path components so '+' in /maps/place/Navy+Pier/... becomes space.
        let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let rawSegments = rawPath.split(separator: "/").map(String.init)
        let decodedSegments = rawSegments.map(decodeFormComponent)

        for (idx, seg) in decodedSegments.enumerated() {
            if seg.hasPrefix("@") {
                let afterAt = String(seg.dropFirst())
                let pieces = afterAt.split(separator: ",")
                if pieces.count >= 2,
                   let coord = parseCoordinatePair("\(pieces[0]),\(pieces[1])", treatZeroZeroAsNil: true),
                   point == nil {
                    point = coord
                }
            } else if seg.lowercased() == "place", idx + 1 < decodedSegments.count {
                let candidate = decodedSegments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && !candidate.hasPrefix("@") && !candidate.lowercased().hasPrefix("data=") {
                    if let coord = parseCoordinatePair(candidate, treatZeroZeroAsNil: true) {
                        if point == nil { point = coord }
                    } else if label == nil {
                        label = candidate
                    }
                }
            } else if seg.lowercased() == "search", idx + 1 < decodedSegments.count {
                let candidate = decodedSegments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && !candidate.hasPrefix("@") && !candidate.lowercased().hasPrefix("data=") {
                    if let coord = parseCoordinatePair(candidate, treatZeroZeroAsNil: true) {
                        if point == nil { point = coord }
                    } else if address == nil {
                        address = candidate
                    }
                }
            } else if seg.lowercased() == "dir", idx + 2 < decodedSegments.count {
                let destSeg = decodedSegments[idx + 2].trimmingCharacters(in: .whitespacesAndNewlines)
                if !destSeg.isEmpty && !destSeg.hasPrefix("@") && !destSeg.lowercased().hasPrefix("data=") {
                    if let coord = parseCoordinatePair(destSeg, treatZeroZeroAsNil: true) {
                        if point == nil { point = coord }
                    } else if address == nil {
                        address = destSeg
                    }
                }
            }
        }

        if let queryParam = nonEmpty(params["destination"]) ?? nonEmpty(params["daddr"]) ?? nonEmpty(params["query"]) ?? nonEmpty(params["q"]) {
            if let coord = parseCoordinatePair(queryParam, treatZeroZeroAsNil: true) {
                if point == nil { point = coord }
            } else if address == nil {
                address = queryParam
            }
        }

        let mode = normalizeOptionalMode(params["travelmode"] ?? params["dirflg"])
        guard point != nil || address != nil || label != nil else { return nil }
        let rawQuery = address ?? label ?? (point.map { "\($0.latitude),\($0.longitude)" } ?? "")
        return ParsedSharedLocation(
            intent: .navigate(mode: mode),
            label: label,
            address: address,
            point: point,
            rawQuery: rawQuery
        )
    }

    // MARK: - Low-Level Helpers

    private static func queryDictionary(for url: URL) -> [String: String] {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return [:]
        }
        return parseFormQueryItems(comps.percentEncodedQuery)
    }

    private static func parseFormQueryItems(_ rawQuery: String?) -> [String: String] {
        guard let rawQuery, !rawQuery.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for pair in rawQuery.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = decodeFormComponent(String(kv[0])).lowercased()
            guard !key.isEmpty else { continue }
            let val = kv.count > 1 ? decodeFormComponent(String(kv[1])) : ""
            if out[key] == nil {
                out[key] = val
            }
        }
        return out
    }

    private static func decodeFormComponent(_ raw: String) -> String {
        let plusAsSpace = raw.replacingOccurrences(of: "+", with: " ")
        return (plusAsSpace.removingPercentEncoding ?? plusAsSpace)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractLatLon(from params: [String: String]) -> NavPoint? {
        if let latStr = nonEmpty(params["lat"]) ?? nonEmpty(params["latitude"]),
           let lonStr = nonEmpty(params["lon"]) ?? nonEmpty(params["lng"]) ?? nonEmpty(params["longitude"]),
           let coord = parseCoordinatePair("\(latStr),\(lonStr)", treatZeroZeroAsNil: true) {
            return coord
        }
        for key in ["ll", "coordinate", "sll", "center"] {
            if let val = nonEmpty(params[key]),
               let coord = parseCoordinatePair(val, treatZeroZeroAsNil: true) {
                return coord
            }
        }
        return nil
    }

    private static func parseCoordinatePair(_ raw: String, treatZeroZeroAsNil: Bool) -> NavPoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let separator: Character = trimmed.contains(",") ? "," : ";"
        let parts = trimmed.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let latText = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let lonText = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lat = Double(latText), let lon = Double(lonText) else { return nil }
        if treatZeroZeroAsNil && abs(lat) < 1e-9 && abs(lon) < 1e-9 {
            return nil
        }
        let point = NavPoint(lat, lon)
        return point.isValid ? point : nil
    }

    private static func normalizeOptionalMode(_ raw: String?) -> String? {
        guard let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lower.isEmpty else {
            return nil
        }
        if validModes.contains(lower) { return lower }
        switch lower {
        case "w", "walk", "foot": return "walking"
        case "c", "b", "bike", "bicycle", "bicycling", "cycle": return "cycling"
        case "d", "drive", "car", "automobile": return "driving"
        default: return nil
        }
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func splitUnescapedSemicolons(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var escaped = false
        for ch in text {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == ";" {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        result.append(current)
        return result
    }

    private static func unescapeVCardComponent(_ text: String) -> String {
        text.replacingOccurrences(of: "\\n", with: ", ")
            .replacingOccurrences(of: "\\N", with: ", ")
            .replacingOccurrences(of: "\\,", with: ",")
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
