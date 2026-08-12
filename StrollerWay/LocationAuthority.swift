import CoreLocation
import Observation

/// Permission, plus the one location fix the map needs to center itself.
///
/// `WalkRecorder` owns a recording session and only asks for permission once the
/// user taps 기록 시작. The map needs the answer earlier than that — without it
/// there is no blue dot and the location button does nothing — so the question
/// lives here, separate from any recording.
@Observable
@MainActor
final class LocationAuthority: NSObject {

    /// One fix, in a form SwiftUI can compare: `CLLocationCoordinate2D` is not
    /// Equatable, so `onChange` cannot watch it directly.
    struct Fix: Equatable {
        let latitude: Double
        let longitude: Double
        let at: Date

        var coordinate: CLLocationCoordinate2D {
            .init(latitude: latitude, longitude: longitude)
        }
    }

    private(set) var status: CLAuthorizationStatus = .notDetermined
    private(set) var fix: Fix?

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        status = manager.authorizationStatus
    }

    var isAuthorized: Bool {
        status == .authorizedWhenInUse || status == .authorizedAlways
    }

    /// True only when the user actively said no — not merely "hasn't been asked".
    var isDenied: Bool {
        status == .denied || status == .restricted
    }

    /// Safe to call on every appearance: the system prompt shows at most once,
    /// and when permission already exists this just starts looking for a fix.
    func requestIfNeeded() {
        switch status {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            startLookingForFix()
        default:
            break
        }
    }

    /// Deliberately not `requestLocation()`: that gives up after one attempt, so
    /// a cold start indoors would leave the map stranded on its fallback forever.
    /// Updates stop the moment a usable fix lands — the map only needs one.
    fileprivate func startLookingForFix() {
        guard fix == nil else { return }
        manager.startUpdatingLocation()
    }

    fileprivate func accept(_ location: CLLocation) {
        guard location.horizontalAccuracy >= 0 else { return }
        fix = Fix(latitude: location.coordinate.latitude,
                  longitude: location.coordinate.longitude,
                  at: location.timestamp)
        manager.stopUpdatingLocation()
    }
}

extension LocationAuthority: CLLocationManagerDelegate {

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.status = manager.authorizationStatus
            // The prompt was still up when the map first asked, so this is the
            // moment the fix becomes gettable.
            if self.isAuthorized { self.startLookingForFix() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in self.accept(last) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        // Transient while a fix is being acquired. Updates stay running, so the
        // map still centers itself as soon as one lands.
    }
}
