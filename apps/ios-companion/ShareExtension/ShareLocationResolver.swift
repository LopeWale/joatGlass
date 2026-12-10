import Foundation
import CoreLocation
import MapKit
import Contacts
import UniformTypeIdentifiers

struct ResolvedShareDestination: Equatable {
    var label: String
    var address: String
    var point: NavPoint?
    var rawQuery: String
}

/// Lightweight (`< 25 MB` extension-safe) location extractor resolving shared
/// `MKMapItem` archives, Apple/Google Maps & `geo:` URLs, vCards, and street addresses.
enum ShareLocationResolver {
    static let mapItemTypeIdentifier = "com.apple.mapkit.map-item"

    static func resolve(from extensionItems: [NSExtensionItem]) async -> ResolvedShareDestination? {
        let providers: [NSItemProvider] = extensionItems.flatMap { $0.attachments ?? [] }

        // 1. Priority 1: com.apple.mapkit.map-item (Apple Maps direct MKMapItem archive — 0 network latency)
        for provider in providers where provider.hasItemConformingToTypeIdentifier(mapItemTypeIdentifier) {
            if let data = await loadData(from: provider, typeIdentifier: mapItemTypeIdentifier),
               let resolved = extractFromMapItemData(data) {
                return resolved
            }
        }

        // 2. Priority 2: public.url (Apple Maps, Google Maps, geo:, geo-navigation:, joatbrain://)
        let urlUTI = UTType.url.identifier
        for provider in providers where provider.hasItemConformingToTypeIdentifier(urlUTI) {
            if let url = await loadURL(from: provider, typeIdentifier: urlUTI) {
                if url.isFileURL && url.pathExtension.lowercased() == "vcf",
                   let vcfData = try? Data(contentsOf: url),
                   let parsedVCF = extractFromVCardData(vcfData) {
                    return await enrichIfNeeded(parsedVCF)
                }
                if let parsed = await resolveSharedURL(url) {
                    return await enrichIfNeeded(parsed)
                }
            }
        }

        // 3. Priority 3: public.vcard (Contacts share / AirDrop address card)
        let vCardUTI = UTType.vCard.identifier
        for provider in providers where provider.hasItemConformingToTypeIdentifier(vCardUTI) {
            if let data = await loadData(from: provider, typeIdentifier: vCardUTI),
               let parsed = extractFromVCardData(data) {
                return await enrichIfNeeded(parsed)
            }
        }

        // 4. Priority 4: public.plain-text (Messages, Mail, Safari, Notes selected address)
        var textCandidates: [String] = []
        for item in extensionItems {
            if let attributed = item.attributedContentText?.string {
                let clean = attributed.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { textCandidates.append(clean) }
            }
        }
        let plainTextUTI = UTType.plainText.identifier
        let genericTextUTI = UTType.text.identifier
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(plainTextUTI),
               let text = await loadText(from: provider, typeIdentifier: plainTextUTI) {
                textCandidates.append(text)
            } else if provider.hasItemConformingToTypeIdentifier(genericTextUTI),
                      let text = await loadText(from: provider, typeIdentifier: genericTextUTI) {
                textCandidates.append(text)
            }
        }

        for candidate in textCandidates {
            if let parsed = SharedAddressParser.parse(plainText: candidate) {
                let base = destination(from: parsed)
                return await enrichIfNeeded(base)
            }
        }

        // Fallback: if short selected text is a place name/address not caught by NSDataDetector, try MKLocalSearch.
        for candidate in textCandidates {
            let collapsed = collapseWhitespace(candidate)
            if !collapsed.isEmpty && collapsed.count <= 200,
               let searched = await searchFirstMapItem(query: collapsed) {
                return searched
            }
        }

        return nil
    }

    static func extractFromMapItemData(_ data: Data) -> ResolvedShareDestination? {
        guard let item = try? NSKeyedUnarchiver.unarchivedObject(ofClass: MKMapItem.self, from: data) else {
            return nil
        }
        return extractFromMapItem(item)
    }

    // MARK: - Internal Extraction & Geocoding Helpers

    private static func extractFromMapItem(_ item: MKMapItem) -> ResolvedShareDestination? {
        let rawCoord = item.location.coordinate
        let rawPoint = NavPoint(rawCoord)
        let isZeroZero = abs(rawPoint.latitude) < 1e-9 && abs(rawPoint.longitude) < 1e-9
        let validPoint: NavPoint? = (rawPoint.isValid && !isZeroZero) ? rawPoint : nil

        let name = collapseWhitespace(item.name ?? "")
        let formattedAddr = collapseWhitespace(
            item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true)
                ?? item.address?.fullAddress
                ?? item.address?.shortAddress
                ?? ""
        )

        guard validPoint != nil || !name.isEmpty || !formattedAddr.isEmpty else {
            return nil
        }

        let coordText = validPoint.map { String(format: "%.5f, %.5f", $0.latitude, $0.longitude) } ?? ""
        let label = !name.isEmpty ? name : (!formattedAddr.isEmpty ? formattedAddr : coordText)
        let rawQuery = !formattedAddr.isEmpty ? formattedAddr : (!name.isEmpty ? name : coordText)

        return ResolvedShareDestination(
            label: label,
            address: formattedAddr,
            point: validPoint,
            rawQuery: rawQuery
        )
    }

    private static func extractFromVCardData(_ data: Data) -> ResolvedShareDestination? {
        if let parsed = SharedAddressParser.parse(vCardData: data) {
            return destination(from: parsed)
        }
        if let contacts = try? CNContactVCardSerialization.contacts(with: data) {
            for contact in contacts {
                guard let postal = contact.postalAddresses.first?.value else { continue }
                let formatted = collapseWhitespace(
                    CNPostalAddressFormatter.string(from: postal, style: .mailingAddress)
                        .replacingOccurrences(of: "\n", with: ", ")
                )
                guard !formatted.isEmpty else { continue }
                let fullName = collapseWhitespace(
                    CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
                )
                let label = fullName.isEmpty ? formatted : fullName
                return ResolvedShareDestination(
                    label: label,
                    address: formatted,
                    point: nil,
                    rawQuery: formatted
                )
            }
        }
        return nil
    }

    private static func resolveSharedURL(_ url: URL) async -> ResolvedShareDestination? {
        if let direct = SharedAddressParser.parse(url: url) {
            return destination(from: direct)
        }
        // Shortened Google/Apple Maps share links (e.g., https://maps.app.goo.gl/...)
        if let host = url.host?.lowercased(),
           host.hasSuffix("goo.gl") || host == "maps.apple" {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3.0
            cfg.timeoutIntervalForResource = 3.5
            let session = URLSession(configuration: cfg)
            var req = URLRequest(url: url)
            req.httpMethod = "HEAD"
            if let (_, resp) = try? await session.data(for: req),
               let redirected = resp.url,
               let parsed = SharedAddressParser.parse(url: redirected) {
                return destination(from: parsed)
            }
        }
        return nil
    }

    private static func destination(from parsed: ParsedSharedLocation) -> ResolvedShareDestination {
        let cleanLabel = collapseWhitespace(parsed.label ?? "")
        let cleanAddress = collapseWhitespace(parsed.address ?? "")
        let cleanQuery = collapseWhitespace(parsed.rawQuery)
        let coordText = parsed.point.map { String(format: "%.5f, %.5f", $0.latitude, $0.longitude) } ?? ""

        let label = !cleanLabel.isEmpty
            ? cleanLabel
            : (!cleanAddress.isEmpty ? cleanAddress : (!cleanQuery.isEmpty ? cleanQuery : coordText))
        let rawQuery = !cleanQuery.isEmpty
            ? cleanQuery
            : (!cleanAddress.isEmpty ? cleanAddress : (!cleanLabel.isEmpty ? cleanLabel : coordText))

        return ResolvedShareDestination(
            label: label,
            address: cleanAddress,
            point: parsed.point,
            rawQuery: rawQuery
        )
    }

    private static func enrichIfNeeded(_ dest: ResolvedShareDestination) async -> ResolvedShareDestination {
        if dest.point != nil {
            return dest
        }
        let query = !dest.rawQuery.isEmpty ? dest.rawQuery : (!dest.address.isEmpty ? dest.address : dest.label)
        guard !query.isEmpty, let searched = await searchFirstMapItem(query: query) else {
            return dest
        }
        var merged = dest
        merged.point = searched.point
        if merged.address.isEmpty {
            merged.address = searched.address
        }
        if merged.label.isEmpty || merged.label == merged.rawQuery {
            if !searched.label.isEmpty {
                merged.label = searched.label
            }
        }
        return merged
    }

    private static func searchFirstMapItem(query: String) async -> ResolvedShareDestination? {
        let trimmed = collapseWhitespace(query)
        guard !trimmed.isEmpty, trimmed.count <= 256 else { return nil }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = [.address, .pointOfInterest]
        guard let response = try? await MKLocalSearch(request: request).start(),
              let first = response.mapItems.first else {
            return nil
        }
        return extractFromMapItem(first)
    }

    // MARK: - NSItemProvider Async Loaders

    private static func loadData(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        if let rawData: Data = await withCheckedContinuation({ cont in
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                cont.resume(returning: data)
            }
        }) {
            return rawData
        }
        return await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let data = item as? Data {
                    cont.resume(returning: data)
                } else if let url = item as? URL, url.isFileURL, let data = try? Data(contentsOf: url) {
                    cont.resume(returning: data)
                } else if let mapItem = item as? MKMapItem,
                          let archived = try? NSKeyedArchiver.archivedData(withRootObject: mapItem, requiringSecureCoding: true) {
                    cont.resume(returning: archived)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private static func loadURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        if provider.canLoadObject(ofClass: URL.self),
           let loadedURL: URL = await withCheckedContinuation({ cont in
               _ = provider.loadObject(ofClass: URL.self) { url, _ in
                   cont.resume(returning: url)
               }
           }) {
            return loadedURL
        }
        return await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let nsurl = item as? NSURL {
                    cont.resume(returning: nsurl as URL)
                } else if let data = item as? Data {
                    if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       let url = URL(string: str) {
                        cont.resume(returning: url)
                    } else if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
                              let first = plist.first as? String,
                              let url = URL(string: first) {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(returning: nil)
                    }
                } else if let str = item as? String,
                          let url = URL(string: str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private static func loadText(from provider: NSItemProvider, typeIdentifier: String) async -> String? {
        if provider.canLoadObject(ofClass: String.self),
           let loadedText: String = await withCheckedContinuation({ cont in
               _ = provider.loadObject(ofClass: String.self) { str, _ in
                   cont.resume(returning: str)
               }
           }) {
            return loadedText
        }
        return await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let str = item as? String {
                    cont.resume(returning: str)
                } else if let nsStr = item as? NSString {
                    cont.resume(returning: nsStr as String)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    cont.resume(returning: str)
                } else if let url = item as? URL {
                    if url.isFileURL, let str = try? String(contentsOf: url, encoding: .utf8) {
                        cont.resume(returning: str)
                    } else {
                        cont.resume(returning: url.absoluteString)
                    }
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
