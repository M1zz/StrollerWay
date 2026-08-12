import Foundation
import CoreLocation
import CoreMotion
import Observation

/// Records a path while the user physically walks it.
///
/// Two sensors, deliberately:
///   - CLLocationManager for the shape of the path
///   - CMAltimeter for *relative* altitude, which is what makes a real grade
///     measurement possible. This is the thing no desk-mapped dataset can give you.
///
/// Requires in Info.plist:
///   NSLocationWhenInUseUsageDescription
///   NSLocationAlwaysAndWhenInUseUsageDescription
///   NSMotionUsageDescription
///   UIBackgroundModes → location
@Observable
@MainActor
final class WalkRecorder: NSObject {

    enum State { case idle, recording, paused }

    private(set) var state: State = .idle
    private(set) var coords: [Coord] = []
    private(set) var distance: CLLocationDistance = 0
    private(set) var currentAccuracy: CLLocationAccuracy = -1
    private(set) var authorizationDenied = false

    /// Barriers the user taps *while walking*, pinned to where they were standing.
    private(set) var pins: [(barrier: Barrier, coord: Coord)] = []

    private let manager = CLLocationManager()
    private let altimeter = CMAltimeter()
    private var lastLocation: CLLocation?
    private var baselineAltitude: Double?
    private var currentRelativeAltitude: Double?
    private var startedAt: Date?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
    }

    /// True only when Info.plist actually declares the location background mode.
    static let backgroundLocationAllowed: Bool = {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        return modes?.contains("location") ?? false
    }()

    // MARK: - Control

    func start() {
        guard state != .recording else { return }
        if state == .idle {
            coords.removeAll()
            pins.removeAll()
            distance = 0
            lastLocation = nil
            baselineAltitude = nil
            startedAt = .now
        }
        state = .recording

        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            authorizationDenied = true
            state = .idle
            return
        default:
            break
        }

        // Keeps recording if the user pockets the phone and keeps pushing.
        // CoreLocation raises — and takes the app down — if this is set without
        // the location background mode, so the capability is checked, not assumed.
        if Self.backgroundLocationAllowed {
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
        }
        manager.startUpdatingLocation()
        startAltimeter()
    }

    func pause() {
        guard state == .recording else { return }
        state = .paused
        manager.stopUpdatingLocation()
        altimeter.stopRelativeAltitudeUpdates()
    }

    /// Returns the cleaned-up result, or nil if the walk was too short to be useful.
    func finish() -> (coords: [Coord], length: CLLocationDistance, maxGrade: Double?, pins: [(Barrier, Coord)])? {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        altimeter.stopRelativeAltitudeUpdates()
        state = .idle

        let simplified = GeoUtils.simplify(coords)
        guard simplified.count >= 2, GeoUtils.length(of: simplified) >= 20 else { return nil }

        return (simplified,
                GeoUtils.length(of: simplified),
                GeoUtils.maxGradePercent(of: coords),   // grade from the *unsimplified* track
                pins)
    }

    func cancel() {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        altimeter.stopRelativeAltitudeUpdates()
        state = .idle
        coords.removeAll()
        pins.removeAll()
        distance = 0
    }

    /// Tap a barrier button mid-walk; it lands at the current position.
    func pin(_ barrier: Barrier) {
        guard let last = coords.last else { return }
        pins.append((barrier, last))
    }

    // MARK: - Altimeter

    private func startAltimeter() {
        guard CMAltimeter.isRelativeAltitudeAvailable() else { return }
        altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            let value = data.relativeAltitude.doubleValue
            if self.baselineAltitude == nil { self.baselineAltitude = value }
            self.currentRelativeAltitude = value - (self.baselineAltitude ?? 0)
        }
    }
}

extension WalkRecorder: CLLocationManagerDelegate {

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            for loc in locations {
                self.currentAccuracy = loc.horizontalAccuracy
                guard self.state == .recording else { continue }
                guard GeoUtils.shouldAccept(loc, after: self.lastLocation) else { continue }

                if let last = self.lastLocation {
                    self.distance += loc.distance(from: last)
                }
                self.lastLocation = loc
                self.coords.append(Coord(lat: loc.coordinate.latitude,
                                         lon: loc.coordinate.longitude,
                                         alt: self.currentRelativeAltitude,
                                         t: loc.timestamp.timeIntervalSince1970))
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            switch manager.authorizationStatus {
            case .denied, .restricted:
                self.authorizationDenied = true
                self.cancel()
            case .authorizedWhenInUse, .authorizedAlways:
                self.authorizationDenied = false
                if self.state == .recording { manager.startUpdatingLocation() }
            default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Transient CoreLocation errors are normal underground; keep the session alive.
    }
}
