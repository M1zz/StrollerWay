import Foundation
import CoreLocation

enum GeoUtils {

    // MARK: - Seoul gate
    //
    // Phase 1 ships Seoul-only so the map never looks empty. Recording outside the
    // box is still allowed and stored — it just isn't promoted on the map yet.
    static let seoulBounds = (
        minLat: 37.413, maxLat: 37.715,
        minLon: 126.734, maxLon: 127.269
    )

    static func isInSeoul(_ c: CLLocationCoordinate2D) -> Bool {
        c.latitude >= seoulBounds.minLat && c.latitude <= seoulBounds.maxLat &&
        c.longitude >= seoulBounds.minLon && c.longitude <= seoulBounds.maxLon
    }

    // MARK: - Length

    static func length(of coords: [Coord]) -> CLLocationDistance {
        guard coords.count > 1 else { return 0 }
        return zip(coords, coords.dropFirst())
            .reduce(0) { $0 + $1.0.location.distance(from: $1.1.location) }
    }

    // MARK: - Grade
    //
    // Barometric relative altitude (CMAltimeter) is precise to ~10cm, which is the
    // only practical way to measure a footpath grade from a phone. GPS altitude is
    // useless here. We take the worst grade over a sliding window so a single noisy
    // fix can't invent a cliff.

    static func maxGradePercent(of coords: [Coord], window: CLLocationDistance = 15) -> Double? {
        let withAlt = coords.filter { $0.alt != nil }
        guard withAlt.count >= 3 else { return nil }

        var worst = 0.0
        var i = 0
        while i < withAlt.count - 1 {
            var j = i + 1
            var run = 0.0
            while j < withAlt.count && run < window {
                run += withAlt[j - 1].location.distance(from: withAlt[j].location)
                j += 1
            }
            guard run >= 5 else { break }
            let rise = abs((withAlt[j - 1].alt ?? 0) - (withAlt[i].alt ?? 0))
            worst = max(worst, rise / run * 100)
            i += 1
        }
        return worst.isFinite ? (worst * 10).rounded() / 10 : nil
    }

    /// Korean accessibility guidance treats ~1/18 (5.6%) as the comfortable ceiling
    /// for a ramp; 8% is where a loaded stroller starts fighting you.
    static func gradeIsSteep(_ percent: Double) -> Bool { percent >= 8 }

    // MARK: - Noise filtering

    /// Discard fixes that are too inaccurate, too close together, or physically
    /// impossible (GPS jumps in urban canyons — very common in central Seoul).
    static func shouldAccept(_ new: CLLocation, after last: CLLocation?) -> Bool {
        guard new.horizontalAccuracy > 0, new.horizontalAccuracy <= 25 else { return false }
        guard let last else { return true }
        let d = new.distance(from: last)
        guard d >= 4 else { return false }
        let dt = new.timestamp.timeIntervalSince(last.timestamp)
        guard dt > 0 else { return false }
        return d / dt <= 4.0   // > 14 km/h on foot means it's a jump, not a step
    }

    // MARK: - Ramer–Douglas–Peucker
    //
    // A 300m walk produces ~70 fixes. Simplifying to ~3m tolerance keeps the shape
    // and roughly halves the payload, which matters because every segment is a
    // CloudKit record fetched over cellular.

    static func simplify(_ coords: [Coord], tolerance: CLLocationDistance = 3) -> [Coord] {
        guard coords.count > 2 else { return coords }
        var keep = [Bool](repeating: false, count: coords.count)
        keep[0] = true
        keep[coords.count - 1] = true
        rdp(coords, 0, coords.count - 1, tolerance, &keep)
        return zip(coords, keep).compactMap { $1 ? $0 : nil }
    }

    private static func rdp(_ pts: [Coord], _ first: Int, _ last: Int,
                            _ tol: CLLocationDistance, _ keep: inout [Bool]) {
        guard last > first + 1 else { return }
        var maxDist = 0.0
        var index = first
        for i in (first + 1)..<last {
            let d = perpendicularDistance(pts[i], pts[first], pts[last])
            if d > maxDist { maxDist = d; index = i }
        }
        if maxDist > tol {
            keep[index] = true
            rdp(pts, first, index, tol, &keep)
            rdp(pts, index, last, tol, &keep)
        }
    }

    private static func perpendicularDistance(_ p: Coord, _ a: Coord, _ b: Coord) -> CLLocationDistance {
        // Local flat-earth projection — fine at street scale.
        let mLat = 111_320.0
        let mLon = 111_320.0 * cos(a.lat * .pi / 180)
        let px = (p.lon - a.lon) * mLon, py = (p.lat - a.lat) * mLat
        let bx = (b.lon - a.lon) * mLon, by = (b.lat - a.lat) * mLat
        let bLen2 = bx * bx + by * by
        guard bLen2 > 0 else { return sqrt(px * px + py * py) }
        let t = max(0, min(1, (px * bx + py * by) / bLen2))
        let dx = px - t * bx, dy = py - t * by
        return sqrt(dx * dx + dy * dy)
    }

    // MARK: - Tiles for the offline cache

    /// ~1.1 km grid key. Used to remember which areas have already been downloaded
    /// so panning the map doesn't re-query CloudKit endlessly.
    static func tileKey(_ c: CLLocationCoordinate2D) -> String {
        String(format: "%.2f_%.2f", (c.latitude * 100).rounded() / 100,
                                     (c.longitude * 100).rounded() / 100)
    }
}
