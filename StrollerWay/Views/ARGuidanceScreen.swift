import SwiftUI
import ARKit
import SceneKit
import CoreLocation

/// Camera-through route guidance: chevrons laid on the pavement ahead.
///
/// Why this and not `ARGeoAnchor`: ARKit's geo-tracking needs Apple's visual
/// positioning coverage, and Seoul is not in it. So the arrows are placed by
/// dead reckoning instead — the session is aligned to gravity and true north,
/// and each route point is converted to a local east/north offset from wherever
/// the phone last got a fix.
///
/// That has an honest limit, and the UI says so rather than hiding it: between
/// tall buildings the compass wanders, and the arrows wander with it. They are
/// a hint about which way to set off, not a lane to follow. The map underneath
/// stays the source of truth.
struct ARGuidanceScreen: View {

    let route: RouteGraph.Route
    let destinationLabel: String

    @Environment(\.dismiss) private var dismiss
    @State private var authority = LocationAuthority()

    /// `LocationAuthority` hands back an Equatable value type; the AR maths
    /// wants distances, so it is lifted back to `CLLocation` here.
    private var here: CLLocation? {
        guard let fix = authority.fix else { return nil }
        return CLLocation(latitude: fix.coordinate.latitude,
                          longitude: fix.coordinate.longitude)
    }
    @State private var headingAccuracy: CLLocationDirection = -1

    private var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    var body: some View {
        ZStack(alignment: .top) {
            if isSupported {
                ARRouteView(route: route,
                            fix: here,
                            headingAccuracy: $headingAccuracy)
                    .ignoresSafeArea()
            } else {
                unsupported
            }

            VStack(spacing: 8) {
                hud
                if isSupported { accuracyNote }
                Spacer()
            }
            .padding()
        }
        .overlay(alignment: .bottom) {
            Button {
                dismiss()
            } label: {
                Label("지도로 돌아가기", systemImage: "map")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Capsule())
            .padding(.bottom, 28)
        }
    }

    private var hud: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "figure.walk")
                Text(destinationLabel.isEmpty ? "목적지" : destinationLabel)
                    .lineLimit(1)
                Spacer()
                Text("\(Int(remaining.rounded()))m")
                    .monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))

            if route.maxGrade >= 8 {
                Text("이 경로 최대 경사 \(route.maxGrade)%")
                    .font(.caption)
                    .foregroundStyle(route.maxGrade >= 25 ? .red : .orange)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    /// The compass is the whole basis for where the arrows point, so its state
    /// is on screen rather than buried. Below ~25° the arrows are worse than
    /// useless — they point confidently at the wrong street.
    @ViewBuilder
    private var accuracyNote: some View {
        if headingAccuracy < 0 || headingAccuracy > 25 {
            Label("나침반이 불안정해요. 화살표 방향을 믿지 말고 지도를 확인해주세요.",
                  systemImage: "location.slash")
                .font(.caption)
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var unsupported: some View {
        VStack(spacing: 12) {
            Image(systemName: "arkit").font(.largeTitle)
            Text("이 기기에서는 AR 안내를 쓸 수 없어요.")
                .font(.subheadline)
            Text("시뮬레이터나 카메라가 없는 기기에서는 동작하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.1))
        .foregroundStyle(.white)
    }

    private var remaining: Double {
        guard let here else { return route.metres }
        // Distance along what's left, from the nearest point on the line.
        var best = Double.greatestFiniteMagnitude
        var index = 0
        for (i, c) in route.coordinates.enumerated() {
            let d = here.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < best { best = d; index = i }
        }
        var total = best
        for i in index..<max(index, route.coordinates.count - 1) {
            let a = route.coordinates[i], b = route.coordinates[i + 1]
            total += CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        return total
    }
}

/// The AR session itself.
private struct ARRouteView: UIViewRepresentable {
    let route: RouteGraph.Route
    let fix: CLLocation?
    @Binding var headingAccuracy: CLLocationDirection

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.automaticallyUpdatesLighting = true
        let config = ARWorldTrackingConfiguration()
        // Without this the scene's -Z is wherever the phone happened to point
        // when the session started, and every arrow is off by that amount.
        config.worldAlignment = .gravityAndHeading
        view.session.run(config)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {
        guard let fix else { return }
        headingAccuracy = context.coordinator.headingAccuracy

        // Rebuild only when the user has actually moved: re-laying the chevrons
        // on every SwiftUI update makes them jitter in place.
        guard context.coordinator.shouldRebuild(for: fix) else { return }
        context.coordinator.lastAnchor = fix

        view.scene.rootNode.childNodes
            .filter { $0.name == "chevron" }
            .forEach { $0.removeFromParentNode() }

        for position in Self.positions(along: route.coordinates, from: fix) {
            let node = Self.chevron()
            node.position = position
            node.name = "chevron"
            view.scene.rootNode.addChildNode(node)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, CLLocationManagerDelegate {
        var lastAnchor: CLLocation?
        var headingAccuracy: CLLocationDirection = -1
        private let manager = CLLocationManager()

        override init() {
            super.init()
            manager.delegate = self
            manager.startUpdatingHeading()
        }

        func locationManager(_ manager: CLLocationManager, didUpdateHeading heading: CLHeading) {
            headingAccuracy = heading.headingAccuracy
        }

        func shouldRebuild(for fix: CLLocation) -> Bool {
            guard let lastAnchor else { return true }
            return fix.distance(from: lastAnchor) > 5
        }
    }

    /// Route points converted to the session's local frame. With
    /// `.gravityAndHeading`, +x is east, -z is north and y is up, so a metric
    /// offset maps straight across.
    ///
    /// Only the next 60 m is drawn. Chevrons further out are a line of specks
    /// on the horizon that drift visibly with every compass wobble, and they
    /// make the near ones harder to read.
    static func positions(along coordinates: [CLLocationCoordinate2D],
                          from fix: CLLocation) -> [SCNVector3] {
        var out: [SCNVector3] = []
        var walked = 0.0
        var previous: CLLocation?

        // Start from the nearest point so the arrows don't lead backwards.
        var nearest = 0
        var best = Double.greatestFiniteMagnitude
        for (i, c) in coordinates.enumerated() {
            let d = fix.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < best { best = d; nearest = i }
        }

        for c in coordinates[nearest...] {
            let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
            if let previous { walked += here.distance(from: previous) }
            previous = here
            if walked > 60 { break }

            let north = (c.latitude - fix.coordinate.latitude) * 111_132
            let east = (c.longitude - fix.coordinate.longitude) * 111_320
                * cos(fix.coordinate.latitude * .pi / 180)
            out.append(SCNVector3(Float(east), -1.2, Float(-north)))
        }
        return out
    }

    static func chevron() -> SCNNode {
        let shape = SCNPlane(width: 0.6, height: 0.6)
        shape.cornerRadius = 0.08
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.systemBlue.withAlphaComponent(0.85)
        material.isDoubleSided = true
        shape.materials = [material]

        let node = SCNNode(geometry: shape)
        // Flat on the ground rather than facing the camera: an arrow lying on
        // the pavement reads as "walk over this", a billboard reads as a sign.
        node.eulerAngles.x = -.pi / 2
        return node
    }
}
