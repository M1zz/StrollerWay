import Foundation
import CoreLocation
import MapKit

/// Seoul's steep streets, graded from 1/5,000 contour lines along the walking
/// network. Built by `Tools/build_slope_roads.py`; provenance in
/// `data/seoul/README.md`.
///
/// This says something about *a road*, not about the ground near it: the grade
/// is measured along the road's own line, so a street that contours around a
/// hill stays clear while the staircase beside it lights up. Curbs, steps and
/// width are still invisible to it, and those stay the job of people actually
/// pushing a stroller.
@MainActor
final class SlopeRoads {

    static let shared = SlopeRoads()

    /// How hard the road itself is, before any obstacle is counted.
    enum Band: UInt8 {
        case hard = 0        // 8–15%  — pushable, but you will feel it
        case veryHard = 1    // 15–25% — most people stop and look for another way
        case impassable = 2  // 25%+   — not a stroller route
    }

    /// A stretch of one road that stays in the same band.
    struct Run: Identifiable {
        let id: Int
        let coordinates: [CLLocationCoordinate2D]
        let band: Band
    }

    /// What the layer can honestly say about a region.
    enum Coverage {
        /// The steep roads in view. Empty means the roads here are walkable —
        /// the data was consulted and found nothing.
        case ready([Run])
        /// More steep road than we can draw without stalling the map. Drawing
        /// part of it would read as "the rest is fine", so the layer asks to be
        /// zoomed into instead.
        case zoomIn
        /// No data bundled. Silence, which is not the same as flat.
        case unavailable
    }

    /// Kept with its bounding box so a region query is a box test per road
    /// rather than a walk over every coordinate.
    private struct Stored {
        let coordinates: [CLLocationCoordinate2D]
        let band: Band
        let minLat, maxLat, minLon, maxLon: Double
    }

    private var roads: [Stored] = []

    /// True once the bundled roads are in memory. False is not an error — the
    /// app simply has no slope layer for wherever the user is.
    private(set) var isLoaded = false

    private init() { load() }

    // MARK: - Loading
    //
    // Format (little endian), written by Tools/build_slope_roads.py:
    //
    //   "SWSR", version:u8, count:u32
    //   per run: band:u8, points:u16,
    //            first point lat:i32 lon:i32 (1e-7°),
    //            then points-1 × (dlat:i16, dlon:i16) against the previous one.
    //
    // Roads are resampled to 25 m, so a delta never approaches the ±0.0033°
    // an i16 holds — the deltas are what keep this a few hundred KB instead of
    // a few megabytes.

    private func load() {
        guard let url = Bundle.main.url(forResource: "seoul_slope_roads", withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 9,
              data.prefix(4) == Data("SWSR".utf8)
        else { return }

        data.withUnsafeBytes { raw in
            let count = Int(raw.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
            roads.reserveCapacity(count)

            var at = 9
            for _ in 0..<count {
                guard at + 3 <= raw.count else { return }
                let rawBand = raw.loadUnaligned(fromByteOffset: at, as: UInt8.self)
                let points = Int(raw.loadUnaligned(fromByteOffset: at + 1, as: UInt16.self))
                at += 3

                let bytes = 8 + max(0, points - 1) * 4
                guard points > 1, at + bytes <= raw.count,
                      let band = Band(rawValue: rawBand)
                else { return }

                var lat = Int32(raw.loadUnaligned(fromByteOffset: at, as: Int32.self))
                var lon = Int32(raw.loadUnaligned(fromByteOffset: at + 4, as: Int32.self))
                at += 8

                var coords: [CLLocationCoordinate2D] = []
                coords.reserveCapacity(points)
                var minLat = Double.greatestFiniteMagnitude, maxLat = -Double.greatestFiniteMagnitude
                var minLon = Double.greatestFiniteMagnitude, maxLon = -Double.greatestFiniteMagnitude

                func append() {
                    let dLat = Double(lat) * 1e-7
                    let dLon = Double(lon) * 1e-7
                    coords.append(.init(latitude: dLat, longitude: dLon))
                    minLat = min(minLat, dLat); maxLat = max(maxLat, dLat)
                    minLon = min(minLon, dLon); maxLon = max(maxLon, dLon)
                }

                append()
                for _ in 1..<points {
                    lat &+= Int32(raw.loadUnaligned(fromByteOffset: at, as: Int16.self))
                    lon &+= Int32(raw.loadUnaligned(fromByteOffset: at + 2, as: Int16.self))
                    at += 4
                    append()
                }

                roads.append(Stored(coordinates: coords, band: band,
                                    minLat: minLat, maxLat: maxLat,
                                    minLon: minLon, maxLon: maxLon))
            }
        }
        isLoaded = !roads.isEmpty
    }

    // MARK: - Query

    /// Steep roads inside `region`, ready to draw.
    ///
    /// `maxRuns` is a floor under frame rate, not a cap on truth: zoomed out
    /// over a hillside neighbourhood the honest answer is thousands of lines,
    /// and drawing them all would stall the map. Past that the region reports
    /// `.zoomIn` rather than handing back a partial picture that looks complete.
    func coverage(in region: MKCoordinateRegion, maxRuns: Int = 1200) -> Coverage {
        guard isLoaded else { return .unavailable }

        let minLat = region.center.latitude - region.span.latitudeDelta / 2
        let maxLat = region.center.latitude + region.span.latitudeDelta / 2
        let minLon = region.center.longitude - region.span.longitudeDelta / 2
        let maxLon = region.center.longitude + region.span.longitudeDelta / 2

        var found: [Run] = []
        for road in roads
        where road.maxLat >= minLat && road.minLat <= maxLat
           && road.maxLon >= minLon && road.minLon <= maxLon {
            if found.count >= maxRuns { return .zoomIn }
            found.append(Run(id: found.count, coordinates: road.coordinates, band: road.band))
        }
        return .ready(found)
    }
}
