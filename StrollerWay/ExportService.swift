import Foundation
import SwiftData

/// The answer to "내가 제공하지 못한다면".
///
/// A community map dies if the data can only be read by the app that made it.
/// Every segment exports as GeoJSON carrying OpenStreetMap-compatible tags, so
/// the corpus can be handed to OSM, to another developer, to a city office, or
/// to whoever picks this up next — with or without the original author.
///
/// Ship this button in Settings from v1, not "later". It is the difference
/// between a community project and a dependency on one person.
enum ExportService {

    static func geoJSON(segments: [LocalSegment]) throws -> Data {
        let features: [[String: Any]] = segments.compactMap { segment in
            let coords = segment.coords
            guard coords.count >= 2 else { return nil }
            return [
                "type": "Feature",
                "geometry": [
                    "type": "LineString",
                    "coordinates": coords.map { [$0.lon, $0.lat] }
                ],
                "properties": osmTags(for: segment)
                    .merging([
                        "strollerway:id": segment.recordName,
                        "strollerway:version": segment.version,
                        "strollerway:confirmed": segment.helpfulCount,
                        "strollerway:recorded": ISO8601DateFormatter().string(from: segment.createdAt),
                        "strollerway:length_m": Int(segment.lengthMeters.rounded())
                    ]) { a, _ in a }
            ]
        }

        let collection: [String: Any] = [
            "type": "FeatureCollection",
            "features": features,
            "license": "ODbL-1.0",
            "note": "Community-recorded stroller accessibility. Compatible with OpenStreetMap tagging."
        ]
        return try JSONSerialization.data(withJSONObject: collection,
                                          options: [.prettyPrinted, .sortedKeys])
    }

    /// Maps the app's vocabulary onto real OSM keys. This is why the barrier enum
    /// was designed around OSM tags rather than invented labels.
    private static func osmTags(for segment: LocalSegment) -> [String: Any] {
        var tags: [String: Any] = ["highway": "footway", "footway": "sidewalk"]

        switch segment.passability {
        case .easy:    tags["wheelchair"] = "yes"
        case .caution: tags["wheelchair"] = "limited"
        case .blocked: tags["wheelchair"] = "no"
        }

        for barrier in segment.barriers {
            switch barrier {
            case .steps, .stairsOverpass: tags["highway"] = "steps"
            case .steepSlope:             tags["incline"] = "steep"
            case .narrow:                 tags["width"] = "0.8"
            case .curbNoRamp:             tags["kerb"] = "raised"
            case .brokenSurface:          tags["smoothness"] = "bad"
            case .roughPaving:            tags["surface"] = "sett"
            case .bollard:                tags["barrier"] = "bollard"
            case .parkedObstacle:         tags["note:obstruction"] = "habitual parking"
            case .noCrossingSignal:       tags["crossing"] = "unmarked"
            case .elevatorOnly:           tags["highway"] = "elevator"
            }
        }

        if let grade = segment.maxGradePercent {
            tags["incline"] = String(format: "%.1f%%", grade)
        }
        if !segment.note.isEmpty {
            tags["description"] = segment.note
        }
        return tags
    }

    static func write(segments: [LocalSegment]) throws -> URL {
        let data = try geoJSON(segments: segments)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("strollerway-\(Int(Date().timeIntervalSince1970)).geojson")
        try data.write(to: url)
        return url
    }
}
