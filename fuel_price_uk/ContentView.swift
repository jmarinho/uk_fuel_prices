//
//  ContentView.swift
//  fuel_price_uk
//
//  Created by Jose Marinho on 2/13/26.
//

import SwiftUI
import CoreLocation
import Combine
import Foundation
import CryptoKit
import CommonCrypto
#if canImport(WidgetKit)
import WidgetKit
#endif

private enum FuelDataError: LocalizedError {
    case invalidResponse
    case csvURLNotFound
    case csvURLDecryptionFailed
    case malformedCSV
    case missingLocation

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "The service returned an invalid response."
        case .csvURLNotFound:
            return "Could not resolve the CSV download URL from the developer portal."
        case .csvURLDecryptionFailed:
            return "Could not decrypt the generated CSV URL response."
        case .malformedCSV:
            return "The downloaded CSV could not be parsed."
        case .missingLocation:
            return "Current location is unavailable. Enable location access to see nearby stations."
        }
    }
}

private struct FuelDataset {
    let stations: [FuelStation]
    let fuelLabels: [String: String]
}

private struct FuelStation: Identifiable {
    let id: String
    let name: String
    let brand: String
    let address: String
    let postcode: String
    let latitude: Double
    let longitude: Double
    let fuelPrices: [String: Double]

    var fullAddress: String {
        [address, postcode]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

private struct NearbyStation: Identifiable {
    let station: FuelStation
    let distanceMiles: Double
    let price: Double

    var id: String { station.id }
}

private enum WidgetSharedStore {
    static let appGroupID = "group.Z.fuel-price-uk"
    static let payloadKey = "widget.nearbyStationsPayload.v1"
}

private struct AppWidgetStationSnapshot: Codable {
    let name: String
    let brand: String
    let address: String
    let price: Double
    let distanceMiles: Double
}

private struct AppWidgetNearbyStationsPayload: Codable {
    let generatedAt: Date
    let fuelLabel: String
    let radiusMiles: Double
    let stations: [AppWidgetStationSnapshot]
}

private struct FuelFinderService {
    private static let guidanceURL = URL(string: "https://www.developer.fuel-finder.service.gov.uk/access-latest-fuelprices")!
    private static let prepareDownloadURL = URL(string: "https://www.developer.fuel-finder.service.gov.uk/internal-api/download-csv")!
    private static let generatedCSVAPIURL = URL(string: "https://www.fuel-finder.service.gov.uk/internal/v1.0.2/csv/generate-presigned-url")!
    private static let encryptedResponseSecret = "8762dae892591b98df04f6badb39550ded3aec52e1227f816367af8d3064ba22"
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()
    private static let amzDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }()

    func fetchDataset() async throws -> FuelDataset {
        debugLog("Fetching guidance page: \(Self.guidanceURL.absoluteString)")
        let csvURL = try await resolveCSVURL()
        debugLog("Resolved CSV URL: \(csvURL.absoluteString)")
        let csvText = try await fetchText(from: csvURL)
        debugLog("CSV length: \(csvText.utf8.count) bytes")
        debugLog("CSV preview:\n\(csvPreview(from: csvText))")
        dumpCSVToTempIfPossible(csvText)
        return try parseStations(from: csvText)
    }

    private func resolveCSVURL() async throws -> URL {
        let html = try await fetchText(from: Self.guidanceURL)
        if let url = firstCSVURL(in: html) {
            return url
        }

        return try await resolveCSVURLFromDownloadAPI()
    }

    private func fetchText(from url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-cache, no-store, max-age=0", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode) else {
            throw FuelDataError.invalidResponse
        }
        debugLog("HTTP \(http.statusCode) from \(url.absoluteString)")
        if let contentType = http.value(forHTTPHeaderField: "Content-Type") {
            debugLog("Content-Type: \(contentType)")
        }
        debugLog("Received \(data.count) bytes")

        if let text = String(data: data, encoding: .utf8) {
            return text
        }

        if let text = String(data: data, encoding: .isoLatin1) {
            return text
        }

        return String(decoding: data, as: UTF8.self)
    }

    private func resolveCSVURLFromDownloadAPI() async throws -> URL {
        debugLog("Falling back to dynamic API flow because page link is placeholder (#).")

        let prepareResponse = try await fetchResponse(from: Self.prepareDownloadURL)
        let responseHeaders: [String: String] = prepareResponse.http.allHeaderFields.reduce(into: [:]) { result, entry in
            guard let key = entry.key as? String else { return }
            result[key] = "\(entry.value)"
        }
        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: responseHeaders,
            for: Self.prepareDownloadURL
        )
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        let generatedResponse = try await fetchResponse(
            from: Self.generatedCSVAPIURL,
            cookieHeader: cookieHeader.isEmpty ? nil : cookieHeader
        )

        let encrypted = try JSONDecoder().decode(EncryptedCSVURLResponse.self, from: generatedResponse.data)
        let decryptedJSON = try decryptGeneratedURLPayload(nxhex: encrypted.nxhex, iv: encrypted.iv)

        guard let decryptedData = decryptedJSON.data(using: .utf8) else {
            throw FuelDataError.csvURLDecryptionFailed
        }

        let payload = try JSONDecoder().decode(GeneratedCSVURLPayload.self, from: decryptedData)
        guard let urlString = payload.data.redirectURL,
              let url = URL(string: urlString),
              url.scheme?.lowercased() == "https" else {
            throw FuelDataError.csvURLNotFound
        }

        debugLog("Resolved CSV URL via API flow.")
        return url
    }

    private func fetchResponse(from url: URL, cookieHeader: String? = nil) async throws -> (data: Data, http: HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-cache, no-store, max-age=0", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode) else {
            throw FuelDataError.invalidResponse
        }
        return (data, http)
    }

    private func decryptGeneratedURLPayload(nxhex: String, iv: String) throws -> String {
        guard let cipherData = Data(hex: nxhex),
              let ivData = Data(hex: iv) else {
            throw FuelDataError.csvURLDecryptionFailed
        }

        let keyHash = SHA256.hash(data: Data(Self.encryptedResponseSecret.utf8))
        let keyData = Data(keyHash)
        guard keyData.count == kCCKeySizeAES256, ivData.count == kCCBlockSizeAES128 else {
            throw FuelDataError.csvURLDecryptionFailed
        }

        var output = Data(count: cipherData.count + kCCBlockSizeAES128)
        var decryptedLength = 0
        let outputLength = output.count

        let status = output.withUnsafeMutableBytes { outputBytes in
            cipherData.withUnsafeBytes { cipherBytes in
                keyData.withUnsafeBytes { keyBytes in
                    ivData.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            keyData.count,
                            ivBytes.baseAddress,
                            cipherBytes.baseAddress,
                            cipherData.count,
                            outputBytes.baseAddress,
                            outputLength,
                            &decryptedLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw FuelDataError.csvURLDecryptionFailed
        }

        output.removeSubrange(decryptedLength ..< output.count)
        guard let text = String(data: output, encoding: .utf8) else {
            throw FuelDataError.csvURLDecryptionFailed
        }
        return text
    }

    private func firstCSVURL(in html: String) -> URL? {
        let candidates = csvCandidates(from: html)
        guard !candidates.isEmpty else {
            return nil
        }

        return candidates.sorted { lhs, rhs in
            let leftScore = csvCandidateScore(for: lhs)
            let rightScore = csvCandidateScore(for: rhs)
            if leftScore == rightScore {
                return lhs.absoluteString > rhs.absoluteString
            }
            return leftScore > rightScore
        }
        .first
    }

    private func csvCandidates(from html: String) -> [URL] {
        let decoded = decodeHTMLEntities(html)
        var urls: [URL] = []
        var seen = Set<String>()

        // Primary strategy: the page button/link text explicitly says "Download the CSV file".
        let buttonPattern = #"<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#
        let buttonMatches = allMatchesWithCaptures(pattern: buttonPattern, in: decoded)
        for captures in buttonMatches {
            guard captures.count >= 3 else { continue }
            let href = captures[1]
            let linkText = stripHTMLTags(captures[2]).lowercased()
            if !linkText.contains("download the csv file") {
                continue
            }
            guard let url = resolveURL(from: href) else {
                continue
            }
            let key = url.absoluteString
            if !seen.contains(key) {
                seen.insert(key)
                urls.append(url)
            }
        }

        if !urls.isEmpty {
            return urls
        }

        // Secondary strategy: any href that looks like a CSV download.
        let hrefPattern = #"href\s*=\s*["']([^"']+)["']"#
        let hrefMatches = allMatches(pattern: hrefPattern, in: decoded, captureGroup: 1)
        for href in hrefMatches where href.lowercased().contains(".csv") {
            guard let url = resolveURL(from: href) else {
                continue
            }
            let key = url.absoluteString
            if !seen.contains(key) {
                seen.insert(key)
                urls.append(url)
            }
        }

        if !urls.isEmpty {
            return urls
        }

        // Fallback for cases where raw CSV links are embedded outside href attributes.
        let directPattern = #"https://[^"'<>\s]+\.csv(?:\?[^"'<>\s]*)?"#
        let directMatches = allMatches(pattern: directPattern, in: decoded)
        for link in directMatches {
            guard let url = resolveURL(from: link) else {
                continue
            }
            let key = url.absoluteString
            if !seen.contains(key) {
                seen.insert(key)
                urls.append(url)
            }
        }

        return urls
    }

    private func allMatches(pattern: String, in text: String, captureGroup: Int = 0) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }

        let fullRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: fullRange)

        return matches.compactMap { match in
            guard captureGroup < match.numberOfRanges,
                  let range = Range(match.range(at: captureGroup), in: text) else {
                return nil
            }
            return String(text[range])
        }
    }

    private func allMatchesWithCaptures(pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }

        let fullRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: fullRange)

        return matches.map { match in
            (0 ..< match.numberOfRanges).compactMap { groupIndex in
                guard let range = Range(match.range(at: groupIndex), in: text) else {
                    return nil
                }
                return String(text[range])
            }
        }
    }

    private func resolveURL(from raw: String) -> URL? {
        let trimmed = decodeHTMLEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty,
              trimmed != "#",
              !lower.hasPrefix("javascript:") else {
            return nil
        }

        let rawURL = URL(string: trimmed, relativeTo: Self.guidanceURL)?.absoluteURL
        guard let rawURL else {
            return nil
        }

        guard var components = URLComponents(url: rawURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.fragment = nil

        guard let normalizedURL = components.url,
              normalizedURL.scheme?.lowercased() == "https" else {
            return nil
        }

        return normalizedURL
    }

    private func csvCandidateScore(for url: URL) -> Int {
        let host = (url.host ?? "").lowercased()
        let full = url.absoluteString.lowercased()
        var score = 0

        if host.contains("amazonaws.com") || host.contains("s3.") {
            score += 1_000
        }
        if full.contains("fuel") || full.contains("forecourt") {
            score += 100
        }
        if full.contains("updated") || full.contains("latest") {
            score += 20
        }
        if let amzDate = amzDate(from: url) {
            score += Int(amzDate.timeIntervalSince1970 / 3600)
        }

        return score
    }

    private func amzDate(from url: URL) -> Date? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name.caseInsensitiveCompare("X-Amz-Date") == .orderedSame })?.value else {
            return nil
        }
        return Self.amzDateFormatter.date(from: value)
    }

    private func decodeHTMLEntities(_ text: String) -> String {
        var output = text
        let replacements = [
            "&amp;": "&",
            "&#38;": "&",
            "&quot;": "\"",
            "&#34;": "\"",
            "&#39;": "'",
            "&#x27;": "'",
            "&lt;": "<",
            "&gt;": ">"
        ]

        for (from, to) in replacements {
            output = output.replacingOccurrences(of: from, with: to)
        }

        return output
    }

    private func stripHTMLTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) else {
            return html
        }
        let range = NSRange(html.startIndex ..< html.endIndex, in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct EncryptedCSVURLResponse: Decodable {
        let nxhex: String
        let iv: String
    }

    private struct GeneratedCSVURLPayload: Decodable {
        let success: Bool
        let data: GeneratedCSVURLData

        struct GeneratedCSVURLData: Decodable {
            let redirectURL: String?

            enum CodingKeys: String, CodingKey {
                case redirectURL = "redirectUrl"
            }
        }
    }

    private func csvPreview(from csvText: String, maxLines: Int = 12, maxChars: Int = 1500) -> String {
        let lines = csvText.components(separatedBy: .newlines)
        let preview = lines.prefix(maxLines).joined(separator: "\n")
        if preview.count <= maxChars {
            return preview
        }
        let endIndex = preview.index(preview.startIndex, offsetBy: maxChars)
        return String(preview[..<endIndex]) + "\n... (truncated)"
    }

    private func dumpCSVToTempIfPossible(_ csvText: String) {
        #if DEBUG
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("fuel_debug_latest.csv")
        guard let data = csvText.data(using: .utf8) else {
            debugLog("Could not encode CSV to UTF-8 for temp dump.")
            return
        }
        do {
            try data.write(to: fileURL, options: .atomic)
            debugLog("Saved CSV snapshot: \(fileURL.path)")
        } catch {
            debugLog("Failed to save CSV snapshot: \(error.localizedDescription)")
        }
        #endif
    }

    private func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
        print("[FuelFinderService] \(message())")
        #endif
    }

    private func parseStations(from csv: String) throws -> FuelDataset {
        let rows = CSVParser.parse(csv)
            .filter { row in
                !row.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }

        guard rows.count > 1 else {
            throw FuelDataError.malformedCSV
        }

        var headers = rows[0]
        if !headers.isEmpty {
            headers[0] = headers[0].replacingOccurrences(of: "\u{FEFF}", with: "")
        }

        let normalizedHeaders = headers.map(normalizeHeader)

        let idIndex = firstIndex(in: normalizedHeaders, candidates: [
            "site_id", "forecourt_site_id", "forecourt_id", "station_id", "id", "forecourts.node_id"
        ])
        let nameIndex = firstIndex(in: normalizedHeaders, candidates: [
            "site_name", "station_name", "forecourt_name", "name", "forecourts.trading_name", "forecourts.brand_name", "mft.name"
        ])
        let brandIndex = firstIndex(in: normalizedHeaders, candidates: [
            "brand", "operator", "trader_name", "company_name", "forecourts.brand_name", "mft.name"
        ])
        let addressIndex = firstIndex(in: normalizedHeaders, candidates: [
            "address", "address_1", "line_1", "street", "forecourts.location.address_line_1"
        ])
        let postcodeIndex = firstIndex(in: normalizedHeaders, candidates: [
            "postcode", "post_code", "zip", "forecourts.location.postcode"
        ])
        let latIndex = firstIndex(in: normalizedHeaders, candidates: [
            "latitude", "lat", "site_latitude", "forecourt_latitude", "forecourts.location.latitude"
        ])
        let lonIndex = firstIndex(in: normalizedHeaders, candidates: [
            "longitude", "lon", "lng", "site_longitude", "forecourt_longitude", "forecourts.location.longitude"
        ])
        let locationIndex = firstIndex(in: normalizedHeaders, candidates: [
            "location", "coordinates", "coord", "point", "geo_point"
        ])

        let fuelTypeIndex = firstIndex(in: normalizedHeaders, candidates: [
            "fuel_type", "fuel_grade", "grade", "product", "fuel"
        ])
        let priceIndex = firstIndex(in: normalizedHeaders, candidates: [
            "price", "price_per_litre", "pump_price", "retail_price"
        ])

        let isLongFormat = (fuelTypeIndex != nil && priceIndex != nil)

        var metadataIndexes = Set<Int>()
        [idIndex, nameIndex, brandIndex, addressIndex, postcodeIndex, latIndex, lonIndex, locationIndex, fuelTypeIndex, priceIndex]
            .compactMap { $0 }
            .forEach { metadataIndexes.insert($0) }

        var fuelLabels: [String: String] = [:]
        var stationsByKey: [String: MutableStation] = [:]

        if isLongFormat {
            for row in rows.dropFirst() {
                guard let fuelTypeIdx = fuelTypeIndex,
                      let priceIdx = priceIndex else {
                    continue
                }

                guard let price = parsePrice(value(at: priceIdx, from: row)) else {
                    continue
                }

                let fuelTypeRaw = value(at: fuelTypeIdx, from: row)
                let fuelKey = canonicalFuelKey(fuelTypeRaw)
                guard !fuelKey.isEmpty else {
                    continue
                }

                if fuelLabels[fuelKey] == nil {
                    fuelLabels[fuelKey] = prettyFuelLabel(from: fuelTypeRaw)
                }

                let stationData = extractStationData(
                    row: row,
                    idIndex: idIndex,
                    nameIndex: nameIndex,
                    brandIndex: brandIndex,
                    addressIndex: addressIndex,
                    postcodeIndex: postcodeIndex,
                    latIndex: latIndex,
                    lonIndex: lonIndex,
                    locationIndex: locationIndex
                )

                guard let latitude = stationData.latitude,
                      let longitude = stationData.longitude else {
                    continue
                }

                let key = stationMergeKey(
                    id: stationData.id,
                    name: stationData.name,
                    latitude: latitude,
                    longitude: longitude
                )

                var mutable = stationsByKey[key] ?? MutableStation(
                    id: stationData.id,
                    name: stationData.name,
                    brand: stationData.brand,
                    address: stationData.address,
                    postcode: stationData.postcode,
                    latitude: latitude,
                    longitude: longitude,
                    fuelPrices: [:]
                )

                if mutable.id.isEmpty { mutable.id = stationData.id }
                if mutable.name.isEmpty { mutable.name = stationData.name }
                if mutable.brand.isEmpty { mutable.brand = stationData.brand }
                if mutable.address.isEmpty { mutable.address = stationData.address }
                if mutable.postcode.isEmpty { mutable.postcode = stationData.postcode }

                mutable.fuelPrices[fuelKey] = price
                stationsByKey[key] = mutable
            }
        } else {
            let priceColumnIndexes = detectWidePriceColumns(
                headers: headers,
                normalizedHeaders: normalizedHeaders,
                rows: Array(rows.dropFirst()),
                metadataIndexes: metadataIndexes
            )

            for (_, header) in priceColumnIndexes {
                let fuelKey = canonicalFuelKey(header)
                if !fuelKey.isEmpty, fuelLabels[fuelKey] == nil {
                    fuelLabels[fuelKey] = prettyFuelLabel(from: header)
                }
            }

            for row in rows.dropFirst() {
                let stationData = extractStationData(
                    row: row,
                    idIndex: idIndex,
                    nameIndex: nameIndex,
                    brandIndex: brandIndex,
                    addressIndex: addressIndex,
                    postcodeIndex: postcodeIndex,
                    latIndex: latIndex,
                    lonIndex: lonIndex,
                    locationIndex: locationIndex
                )

                guard let latitude = stationData.latitude,
                      let longitude = stationData.longitude else {
                    continue
                }

                var prices: [String: Double] = [:]
                for (columnIndex, header) in priceColumnIndexes {
                    guard let parsed = parsePrice(value(at: columnIndex, from: row)) else {
                        continue
                    }
                    let fuelKey = canonicalFuelKey(header)
                    if !fuelKey.isEmpty {
                        prices[fuelKey] = parsed
                    }
                }

                guard !prices.isEmpty else {
                    continue
                }

                let key = stationMergeKey(
                    id: stationData.id,
                    name: stationData.name,
                    latitude: latitude,
                    longitude: longitude
                )

                var mutable = stationsByKey[key] ?? MutableStation(
                    id: stationData.id,
                    name: stationData.name,
                    brand: stationData.brand,
                    address: stationData.address,
                    postcode: stationData.postcode,
                    latitude: latitude,
                    longitude: longitude,
                    fuelPrices: [:]
                )

                if mutable.id.isEmpty { mutable.id = stationData.id }
                if mutable.name.isEmpty { mutable.name = stationData.name }
                if mutable.brand.isEmpty { mutable.brand = stationData.brand }
                if mutable.address.isEmpty { mutable.address = stationData.address }
                if mutable.postcode.isEmpty { mutable.postcode = stationData.postcode }

                for (fuelKey, price) in prices {
                    mutable.fuelPrices[fuelKey] = price
                }
                stationsByKey[key] = mutable
            }
        }

        let stations = stationsByKey.values.compactMap { mutable -> FuelStation? in
            guard let latitude = mutable.latitude,
                  let longitude = mutable.longitude,
                  !mutable.fuelPrices.isEmpty else {
                return nil
            }

            let id = mutable.id.isEmpty
                ? stationMergeKey(id: "", name: mutable.name, latitude: latitude, longitude: longitude)
                : mutable.id

            return FuelStation(
                id: id,
                name: mutable.name.isEmpty ? "Unnamed Station" : mutable.name,
                brand: mutable.brand,
                address: mutable.address,
                postcode: mutable.postcode,
                latitude: latitude,
                longitude: longitude,
                fuelPrices: mutable.fuelPrices
            )
        }

        guard !stations.isEmpty else {
            throw FuelDataError.malformedCSV
        }

        return FuelDataset(stations: stations, fuelLabels: fuelLabels)
    }

    private func detectWidePriceColumns(
        headers: [String],
        normalizedHeaders: [String],
        rows: [[String]],
        metadataIndexes: Set<Int>
    ) -> [(Int, String)] {
        let fuelKeywords = [
            "price", "fuel_price", "diesel", "petrol", "e10", "e5", "b7", "b10", "premium", "super", "unleaded", "hvo", "lpg"
        ]

        var indexes: [(Int, String)] = []
        for (idx, header) in headers.enumerated() {
            if metadataIndexes.contains(idx) {
                continue
            }
            let normalized = normalizedHeaders[idx]
            if fuelKeywords.contains(where: { normalized.contains($0) }) {
                indexes.append((idx, header))
            }
        }

        if !indexes.isEmpty {
            return indexes
        }

        // Fallback: infer numeric price columns when headers are not descriptive.
        var inferred: [(Int, String)] = []
        for (idx, header) in headers.enumerated() {
            if metadataIndexes.contains(idx) {
                continue
            }

            var parseCount = 0
            for row in rows.prefix(100) {
                if parsePrice(value(at: idx, from: row)) != nil {
                    parseCount += 1
                }
            }

            if parseCount >= 3 {
                inferred.append((idx, header))
            }
        }

        return inferred
    }

    private func extractStationData(
        row: [String],
        idIndex: Int?,
        nameIndex: Int?,
        brandIndex: Int?,
        addressIndex: Int?,
        postcodeIndex: Int?,
        latIndex: Int?,
        lonIndex: Int?,
        locationIndex: Int?
    ) -> StationData {
        let id = value(at: idIndex, from: row)
        let name = value(at: nameIndex, from: row)
        let brand = value(at: brandIndex, from: row)
        let address = value(at: addressIndex, from: row)
        let postcode = value(at: postcodeIndex, from: row)

        let coordinate = parseCoordinate(
            latitudeText: value(at: latIndex, from: row),
            longitudeText: value(at: lonIndex, from: row),
            locationText: value(at: locationIndex, from: row)
        )

        return StationData(
            id: id,
            name: name,
            brand: brand,
            address: address,
            postcode: postcode,
            latitude: coordinate?.0,
            longitude: coordinate?.1
        )
    }

    private func parseCoordinate(latitudeText: String, longitudeText: String, locationText: String) -> (Double, Double)? {
        if let latitude = normalizedDouble(from: latitudeText),
           let longitude = normalizedDouble(from: longitudeText),
           isValidCoordinate(latitude: latitude, longitude: longitude) {
            return (latitude, longitude)
        }

        let trimmedLocation = locationText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLocation.isEmpty {
            return nil
        }

        let numberPattern = #"-?\d+(?:\.\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: numberPattern) else {
            return nil
        }

        let matches = regex.matches(
            in: trimmedLocation,
            options: [],
            range: NSRange(trimmedLocation.startIndex ..< trimmedLocation.endIndex, in: trimmedLocation)
        )

        let numbers = matches.compactMap { match -> Double? in
            guard let range = Range(match.range, in: trimmedLocation) else {
                return nil
            }
            return Double(trimmedLocation[range])
        }

        guard numbers.count >= 2 else {
            return nil
        }

        // Common WKT format is POINT(longitude latitude).
        if trimmedLocation.uppercased().contains("POINT") {
            let longitude = numbers[0]
            let latitude = numbers[1]
            if isValidCoordinate(latitude: latitude, longitude: longitude) {
                return (latitude, longitude)
            }
        }

        let first = numbers[0]
        let second = numbers[1]

        if isValidCoordinate(latitude: first, longitude: second) {
            return (first, second)
        }
        if isValidCoordinate(latitude: second, longitude: first) {
            return (second, first)
        }

        return nil
    }

    private func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        (-90.0 ... 90.0).contains(latitude) && (-180.0 ... 180.0).contains(longitude)
    }

    private func normalizedDouble(from raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return nil
        }

        let normalized = trimmed
            .replacingOccurrences(of: ",", with: ".")
            .filter { "0123456789.-".contains($0) }

        guard !normalized.isEmpty else {
            return nil
        }

        return Double(normalized)
    }

    private func parsePrice(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return nil
        }

        var normalized = trimmed
            .replacingOccurrences(of: "£", with: "")
            .replacingOccurrences(of: "p", with: "")
            .replacingOccurrences(of: ",", with: ".")
            .filter { "0123456789.-".contains($0) }

        if normalized.isEmpty {
            return nil
        }

        if normalized.first == "." {
            normalized = "0" + normalized
        }

        guard var value = Double(normalized) else {
            return nil
        }

        // Some datasets express prices as pence per litre (for example 154.9).
        if value > 20.0 {
            value /= 100.0
        }

        guard value >= 0.5 && value <= 5.0 else {
            return nil
        }

        return value
    }

    private func value(at index: Int?, from row: [String]) -> String {
        guard let idx = index, idx >= 0, idx < row.count else {
            return ""
        }
        return row[idx].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizeHeader(_ header: String) -> String {
        canonicalFuelKey(header)
    }

    private func canonicalFuelKey(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.isEmpty {
            return ""
        }

        var output = ""
        var previousWasUnderscore = false

        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                output.unicodeScalars.append(scalar)
                previousWasUnderscore = false
            } else if !previousWasUnderscore {
                output.append("_")
                previousWasUnderscore = true
            }
        }

        return output.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private func prettyFuelLabel(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Fuel"
        }

        let canonical = canonicalFuelKey(trimmed)
        if let range = canonical.range(of: "fuel_price_") {
            let suffix = String(canonical[range.upperBound...])
                .replacingOccurrences(of: "_", with: "")
                .uppercased()
            if !suffix.isEmpty {
                return suffix
            }
        }
        if canonical.hasPrefix("e"), canonical.count <= 4 {
            return canonical.uppercased()
        }
        if canonical.hasPrefix("b"), canonical.count <= 4 {
            return canonical.uppercased()
        }

        return trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .capitalized
    }

    private func firstIndex(in normalizedHeaders: [String], candidates: [String]) -> Int? {
        let candidateSet = Set(candidates.map(canonicalFuelKey))
        for (index, header) in normalizedHeaders.enumerated() {
            if candidateSet.contains(header) {
                return index
            }
        }
        return nil
    }

    private func stationMergeKey(id: String, name: String, latitude: Double, longitude: Double) -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedId.isEmpty {
            return trimmedId
        }

        let normalizedName = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(normalizedName)|\(String(format: "%.6f", latitude))|\(String(format: "%.6f", longitude))"
    }

    private struct MutableStation {
        var id: String
        var name: String
        var brand: String
        var address: String
        var postcode: String
        var latitude: Double?
        var longitude: Double?
        var fuelPrices: [String: Double]
    }

    private struct StationData {
        let id: String
        let name: String
        let brand: String
        let address: String
        let postcode: String
        let latitude: Double?
        let longitude: Double?
    }
}

private extension Data {
    init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count.isMultiple(of: 2) else {
            return nil
        }

        var data = Data(capacity: trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            let byteString = trimmed[index ..< next]
            guard let byte = UInt8(byteString, radix: 16) else {
                return nil
            }
            data.append(byte)
            index = next
        }
        self = data
    }
}

private struct CSVParser {
    static func parse(_ input: String) -> [[String]] {
        let characters = Array(input)
        var rows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var isInsideQuotes = false
        var index = 0

        while index < characters.count {
            let character = characters[index]

            if character == "\"" {
                let nextIndex = index + 1
                if isInsideQuotes, nextIndex < characters.count, characters[nextIndex] == "\"" {
                    cell.append("\"")
                    index += 1
                } else {
                    isInsideQuotes.toggle()
                }
            } else if character == ",", !isInsideQuotes {
                row.append(cell)
                cell = ""
            } else if (character == "\n" || character == "\r"), !isInsideQuotes {
                if character == "\r", index + 1 < characters.count, characters[index + 1] == "\n" {
                    index += 1
                }

                row.append(cell)
                rows.append(row)

                row = []
                cell = ""
            } else {
                cell.append(character)
            }

            index += 1
        }

        if !cell.isEmpty || !row.isEmpty {
            row.append(cell)
            rows.append(row)
        }

        return rows
    }
}

@MainActor
private final class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var location: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 100
        authorizationStatus = manager.authorizationStatus
    }

    func start() {
        switch authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        case .denied, .restricted:
            break
        @unknown default:
            break
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        location = locations.last
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Keep existing location if available.
    }
}

@MainActor
private final class FuelPricesViewModel: ObservableObject {
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var stations: [FuelStation] = []
    @Published var fuelLabels: [String: String] = [:]
    @Published var availableFuelKeys: [String] = []
    @Published var selectedFuelKey = ""
    @Published var radiusMiles = 5.0 {
        didSet {
            refreshNearbyStations()
        }
    }
    @Published var nearbyStations: [NearbyStation] = []

    private let service = FuelFinderService()
    private var currentLocation: CLLocation?

    func refresh() async {
        isLoading = true
        errorMessage = nil

        do {
            let dataset = try await service.fetchDataset()
            stations = dataset.stations
            fuelLabels = dataset.fuelLabels

            let fuelKeys = Set(stations.flatMap { $0.fuelPrices.keys })
            availableFuelKeys = fuelKeys.sorted {
                fuelLabel(for: $0) < fuelLabel(for: $1)
            }

            if !availableFuelKeys.contains(selectedFuelKey) {
                selectedFuelKey = availableFuelKeys.first ?? ""
            }

            refreshNearbyStations()
        } catch {
            errorMessage = error.localizedDescription
            stations = []
            nearbyStations = []
            persistWidgetPayload()
        }

        isLoading = false
    }

    func updateLocation(_ location: CLLocation?) {
        currentLocation = location
        refreshNearbyStations()
    }

    func selectFuel(_ key: String) {
        selectedFuelKey = key
        refreshNearbyStations()
    }

    func fuelLabel(for key: String) -> String {
        if let label = fuelLabels[key], !label.isEmpty {
            return label
        }
        return key
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    private func refreshNearbyStations() {
        guard let currentLocation else {
            nearbyStations = []
            persistWidgetPayload()
            return
        }

        guard !selectedFuelKey.isEmpty else {
            nearbyStations = []
            persistWidgetPayload()
            return
        }

        let radiusMeters = radiusMiles * 1609.344

        let ranked = stations.compactMap { station -> NearbyStation? in
            guard let selectedPrice = station.fuelPrices[selectedFuelKey] else {
                return nil
            }

            let stationLocation = CLLocation(latitude: station.latitude, longitude: station.longitude)
            let distanceMeters = currentLocation.distance(from: stationLocation)

            guard distanceMeters <= radiusMeters else {
                return nil
            }

            return NearbyStation(
                station: station,
                distanceMiles: distanceMeters / 1609.344,
                price: selectedPrice
            )
        }
        .sorted { left, right in
            if left.price == right.price {
                return left.distanceMiles < right.distanceMiles
            }
            return left.price < right.price
        }

        nearbyStations = Array(ranked.prefix(5))
        persistWidgetPayload()
    }

    private func persistWidgetPayload() {
        guard let defaults = UserDefaults(suiteName: WidgetSharedStore.appGroupID) else {
            return
        }

        let payload = AppWidgetNearbyStationsPayload(
            generatedAt: Date(),
            fuelLabel: fuelLabel(for: selectedFuelKey.isEmpty ? "Fuel" : selectedFuelKey),
            radiusMiles: radiusMiles,
            stations: nearbyStations.map { item in
                AppWidgetStationSnapshot(
                    name: item.station.name,
                    brand: item.station.brand,
                    address: item.station.fullAddress,
                    price: item.price,
                    distanceMiles: item.distanceMiles
                )
            }
        )

        guard let encoded = try? JSONEncoder().encode(payload) else {
            return
        }

        defaults.set(encoded, forKey: WidgetSharedStore.payloadKey)

        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: "FuelPriceListWidget")
        #endif
    }
}

struct ContentView: View {
    @StateObject private var viewModel = FuelPricesViewModel()
    @StateObject private var locationService = LocationService()

    var body: some View {
        NavigationStack {
            Form {
                Section("Search") {
                    HStack {
                        Text("Radius")
                        Spacer()
                        Text(String(format: "%.1f miles", viewModel.radiusMiles))
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: $viewModel.radiusMiles, in: 1 ... 30, step: 0.5)

                    if !viewModel.availableFuelKeys.isEmpty {
                        Picker("Fuel", selection: Binding(
                            get: { viewModel.selectedFuelKey },
                            set: { viewModel.selectFuel($0) }
                        )) {
                            ForEach(viewModel.availableFuelKeys, id: \.self) { key in
                                Text(viewModel.fuelLabel(for: key)).tag(key)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    Button("Refresh Fuel Data") {
                        Task {
                            await viewModel.refresh()
                        }
                    }
                }

                Section("Location") {
                    if let location = locationService.location {
                        Text(String(format: "Lat %.4f, Lon %.4f", location.coordinate.latitude, location.coordinate.longitude))
                            .font(.footnote)
                    } else {
                        Text("Current location unavailable")
                            .foregroundStyle(.secondary)
                    }

                    if locationService.authorizationStatus == .denied || locationService.authorizationStatus == .restricted {
                        Text("Location permission is required to filter nearby stations.")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section("Cheapest Stations") {
                    if viewModel.isLoading {
                        ProgressView("Loading latest fuel data...")
                    } else if let error = viewModel.errorMessage {
                        Text(error)
                            .foregroundStyle(.red)
                    } else if locationService.location == nil {
                        Text(FuelDataError.missingLocation.localizedDescription)
                            .foregroundStyle(.secondary)
                    } else if viewModel.nearbyStations.isEmpty {
                        Text("No stations were found inside the selected radius for this fuel type.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.nearbyStations) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.station.name)
                                    .font(.headline)

                                if !item.station.brand.isEmpty {
                                    Text(item.station.brand)
                                        .font(.subheadline)
                                }

                                if !item.station.fullAddress.isEmpty {
                                    Text(item.station.fullAddress)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }

                                HStack {
                                    Text(String(format: "£%.3f / litre", item.price))
                                    Spacer()
                                    Text(String(format: "%.1f miles", item.distanceMiles))
                                        .foregroundStyle(.secondary)
                                }
                                .font(.footnote)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("UK Fuel Prices")
        }
        .task {
            locationService.start()
            viewModel.updateLocation(locationService.location)
            await viewModel.refresh()
        }
        .onReceive(locationService.$location) { location in
            viewModel.updateLocation(location)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
