import Foundation
import CoreLocation
import MapKit

/// Seoul's 2,194 subway entrances, used as anchors for blockage reports.
/// Built by `Tools/build_station_exits.py` from OpenStreetMap.
///
/// A report pinned to a free coordinate is a pin nobody can search for, and the
/// same twelve steps end up reported five times at five slightly different
/// spots. An entrance is the opposite: numbered, immovable, and exactly where a
/// stroller gets stuck. Anchoring collapses duplicates and gives a report a name
/// someone would say out loud — "삼성역 5번 출구".
///
/// What this is *not* is an accessibility database. OSM has no wheelchair tag on
/// 77% of these, so the layer says "nobody has checked this one" and never "this
/// one is fine".
@MainActor
final class StationExits {

    static let shared = StationExits()

    struct Exit: Identifiable, Hashable {
        let id: Int
        let coordinate: CLLocationCoordinate2D
        let station: String
        let ref: String
        /// OSM's own tag, where it exists. Empty for most.
        let wheelchair: String
        /// A lift within 80 m. A hint that the entrance may be usable — never
        /// proof, and its absence is the signal we actually act on.
        let liftNearby: Bool

        /// "삼성역 5번 출구". The station name in OSM has no 역 suffix, except
        /// where it does.
        var label: String {
            let name = station.hasSuffix("역") ? station : station + "역"
            return ref.isEmpty ? name : "\(name) \(ref)번 출구"
        }

        static func == (a: Exit, b: Exit) -> Bool { a.id == b.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private struct Row: Decodable {
        let lat: Double
        let lon: Double
        let ref: String
        let wheelchair: String
        let station: String
        let liftNearby: Bool
    }

    private(set) var all: [Exit] = []
    private(set) var isLoaded = false

    private init() { load() }

    private func load() {
        guard let url = Bundle.main.url(forResource: "seoul_station_exits", withExtension: "json"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let rows = try? JSONDecoder().decode([Row].self, from: data)
        else { return }

        all = rows.enumerated().map { index, row in
            Exit(id: index,
                 coordinate: .init(latitude: row.lat, longitude: row.lon),
                 station: row.station,
                 ref: row.ref,
                 wheelchair: row.wheelchair,
                 liftNearby: row.liftNearby)
        }
        isLoaded = !all.isEmpty
    }

    /// The entrance a report at `coordinate` might belong to, with how far away
    /// it is.
    ///
    /// The distance is returned rather than swallowed because the app shows it:
    /// a silent snap to the wrong exit sends the next person to the far side of
    /// a six-lane road, and only the person standing there can tell 20 m from
    /// 120 m. So the suggestion is offered with its distance attached and never
    /// applied on its own.
    ///
    /// 150 m rather than something tight: exits sprawl, a phone's idea of where
    /// you are is not exact, and offering nothing forces the reporter to type a
    /// name by hand — which is how the same steps end up under five spellings.
    func nearest(to coordinate: CLLocationCoordinate2D,
                 within metres: CLLocationDistance = 150) -> (exit: Exit, distance: CLLocationDistance)? {
        guard isLoaded else { return nil }
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var best: (exit: Exit, distance: CLLocationDistance)?
        for exit in all {
            let d = here.distance(from: CLLocation(latitude: exit.coordinate.latitude,
                                                   longitude: exit.coordinate.longitude))
            guard d <= metres else { continue }
            if best == nil || d < best!.distance { best = (exit, d) }
        }
        return best
    }

    /// Entrances inside `region`, for the "nobody has checked this" layer.
    ///
    /// Capped the same way the slope layer is: zoomed out over central Seoul the
    /// honest answer is hundreds of pins, and a map covered in grey dots hides
    /// the reports that are the point.
    func exits(in region: MKCoordinateRegion, limit: Int = 60) -> [Exit] {
        guard isLoaded else { return [] }
        let minLat = region.center.latitude - region.span.latitudeDelta / 2
        let maxLat = region.center.latitude + region.span.latitudeDelta / 2
        let minLon = region.center.longitude - region.span.longitudeDelta / 2
        let maxLon = region.center.longitude + region.span.longitudeDelta / 2

        var found: [Exit] = []
        for exit in all
        where exit.coordinate.latitude >= minLat && exit.coordinate.latitude <= maxLat
           && exit.coordinate.longitude >= minLon && exit.coordinate.longitude <= maxLon {
            if found.count >= limit { return [] }   // too many to be useful — show none
            found.append(exit)
        }
        return found
    }
}
