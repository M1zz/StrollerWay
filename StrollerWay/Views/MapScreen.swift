import SwiftUI
import MapKit
import SwiftData
import CoreLocation
import UIKit
import TipKit

struct MapScreen: View {
    @Environment(\.modelContext) private var context
    @Environment(SyncCoordinator.self) private var sync

    @Query(filter: #Predicate<LocalSegment> { $0.isCurrent })
    private var segments: [LocalSegment]

    @Query private var blockages: [LocalBlockage]

    /// Where the map sits until it knows where the user is.
    private static let seoulFallback = MKCoordinateRegion(
        center: .init(latitude: 37.5665, longitude: 126.9780),
        span: .init(latitudeDelta: 0.02, longitudeDelta: 0.02)
    )

    @State private var locationAuthority = LocationAuthority()
    @State private var camera: MapCameraPosition = .region(MapScreen.seoulFallback)
    @State private var selected: LocalSegment?
    @State private var showRecorder = false
    @State private var visibleCenter = CLLocationCoordinate2D(latitude: 37.5665, longitude: 126.9780)
    @State private var outsideSeoul = false
    @State private var hasCenteredOnUser = false
    @State private var slope: SlopeRoads.Coverage = .ready([])
    @AppStorage("mapLayers") private var layerStorage = MapLayers.defaults.storage
    @State private var showLayerSheet = false
    /// Dismissed for good once read. It's a notice about coverage, not a
    /// warning — re-announcing it every launch is just noise.
    @AppStorage("seoulNoticeDismissed") private var seoulNoticeDismissed = false

    @State private var plan = RoutePlan()
    @State private var routing = false
    @State private var routeResult: RouteGraph.Result?
    @State private var routeChoice: RouteChoice = .stroller
    @State private var showAR = false
    /// The from/to fields are only up while there is nothing to show.
    @State private var editingPlan = true

    @State private var selectedBlockage: LocalBlockage?
    @State private var draft: BlockageDraft?
    @State private var showReportSheet = false
    @State private var placing: Placement?

    /// Putting a point on the map by panning under a fixed crosshair rather than
    /// by tapping it. A tap gesture over a `Map` fights the map's own handling and
    /// puts the point under the user's thumb; a crosshair is precise, works
    /// one-handed, and lets you zoom in on the spot before committing.
    private enum Placement {
        case blockage
        case detour
        case origin
        case destination

        var title: String {
            switch self {
            case .blockage:    return "막힌 지점을 가운데에 두세요"
            case .detour:      return "돌아가는 지점을 가운데에 두세요"
            case .origin:      return "출발지를 가운데에 두세요"
            case .destination: return "도착지를 가운데에 두세요"
            }
        }

        var symbol: String {
            switch self {
            case .blockage:    return "xmark.octagon.fill"
            case .detour:      return "arrow.triangle.turn.up.right.diamond.fill"
            case .origin:      return "circle.circle.fill"
            case .destination: return "mappin.circle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .blockage:    return .red
            case .detour:      return .teal
            case .origin:      return .green
            case .destination: return .red
            }
        }
    }

    @State private var uncheckedExits: [StationExits.Exit] = []

    /// The map's own frame, so the crosshair's screen point can be converted
    /// back to a coordinate. See the note on `MapReader` in `body`.
    @State private var mapSize: CGSize = .zero

    private var layers: Binding<MapLayers> {
        Binding(get: { MapLayers(storage: layerStorage) },
                set: { layerStorage = $0.storage })
    }
    private var shown: MapLayers { MapLayers(storage: layerStorage) }

    /// Steep roads to draw right now, filtered to the bands that are switched
    /// on. Empty when both are off or the region is too wide — the banner
    /// explains which.
    private var slopeRuns: [SlopeRoads.Run] {
        guard case .ready(let runs) = slope else { return [] }
        return runs.filter { run in
            switch run.band {
            case .impassable:      return shown.impassableRoads
            case .hard, .veryHard: return shown.hardRoads
            }
        }
    }

    /// Subway entrances nobody has reported on yet, so the map can ask for the
    /// thing it needs instead of just looking empty.
    ///
    /// An entrance drops off this list as soon as any report sits within 40 m of
    /// it — the report is the answer, whatever it says.
    private func refreshUncheckedExits(in region: MKCoordinateRegion) {
        let candidates = StationExits.shared.exits(in: region)
        guard !candidates.isEmpty else { uncheckedExits = []; return }

        let reported = blockages.map { CLLocation(latitude: $0.lat, longitude: $0.lon) }
        uncheckedExits = candidates.filter { exit in
            let here = CLLocation(latitude: exit.coordinate.latitude,
                                  longitude: exit.coordinate.longitude)
            return !reported.contains { $0.distance(from: here) < 40 }
        }
    }

    var body: some View {
        NavigationStack {
            // MapReader, not the camera's region centre: the crosshair is drawn
            // in the middle of the map's *frame*, while `region.center` is the
            // middle of what the bottom bar leaves uncovered. Those are about
            // 160 m apart here, so reading the region centre would file every
            // report a block away from where the user pointed. Converting the
            // crosshair's own point makes the two identical by construction.
            MapReader { proxy in
            Map(position: $camera) {
                UserAnnotation()

                // Steep roads go down first: they're background for the walked
                // segments, never a substitute for them. Drawn wider than a
                // segment so a reported route sits cleanly on top of its own
                // hill rather than fighting it.
                ForEach(slopeRuns) { run in
                    MapPolyline(coordinates: run.coordinates)
                        .stroke(run.band.tint,
                                style: StrokeStyle(lineWidth: run.band.width,
                                                   lineCap: .round,
                                                   lineJoin: .round))
                }

                ForEach(shown.walkedSegments ? segments : []) { segment in
                    let coords = segment.coords.map(\.coordinate)

                    MapPolyline(coordinates: coords)
                        .stroke(
                            color(for: segment),
                            style: StrokeStyle(
                                lineWidth: segment.isCorroborated ? 6 : 4,
                                lineCap: .round,
                                lineJoin: .round,
                                // Unconfirmed contributions read as provisional.
                                dash: segment.isCorroborated ? [] : [10, 6]
                            )
                        )

                    // Polylines aren't hit-testable in SwiftUI Map, so a small
                    // handle at the midpoint carries the tap target.
                    if let mid = coords[safe: coords.count / 2] {
                        Annotation("", coordinate: mid) {
                            Button { selected = segment } label: {
                                ZStack {
                                    Circle().fill(.background).frame(width: 26, height: 26)
                                    Circle().strokeBorder(color(for: segment), lineWidth: 3)
                                        .frame(width: 26, height: 26)
                                    if segment.needsWorkCount > 0 {
                                        Image(systemName: "exclamationmark")
                                            .font(.caption2.bold())
                                            .foregroundStyle(color(for: segment))
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .annotationTitles(.hidden)
                    }
                }

                // The route sits above every data layer: it is the answer to a
                // question the user just asked, and nothing may cover it.
                if case .ready(let stroller, let nav) = routeResult {
                    // The unchosen route stays on screen but recedes, so the two
                    // can be compared by switching rather than by remembering.
                    if let nav {
                        let picked = routeChoice == .nav
                        MapPolyline(coordinates: nav.coordinates)
                            .stroke(picked ? Color.orange : Color.secondary.opacity(0.45),
                                    style: StrokeStyle(lineWidth: picked ? 7 : 4,
                                                       lineCap: .round, lineJoin: .round,
                                                       dash: picked ? [] : [3, 9]))
                    }
                    let pickedStroller = routeChoice == .stroller
                    MapPolyline(coordinates: stroller.coordinates)
                        .stroke(pickedStroller
                                ? (stroller.isStrollerPassable ? Color.blue : Color.red)
                                : Color.blue.opacity(0.35),
                                style: StrokeStyle(lineWidth: pickedStroller ? 7 : 4,
                                                   lineCap: .round, lineJoin: .round,
                                                   dash: pickedStroller ? [] : [3, 9]))

                    // Why this route is the one being warned about: a pin on the
                    // worst climb, and one on every reported blockage it crosses.
                    let chosen = routeChoice == .nav ? (nav ?? stroller) : stroller
                    if let worst = chosen.worstPoint, chosen.maxGrade >= 8 {
                        Annotation("", coordinate: worst) {
                            HazardBadge(text: "\(chosen.maxGrade)%",
                                        tint: chosen.maxGrade >= 25 ? .red : .orange)
                        }
                        .annotationTitles(.hidden)
                    }
                    ForEach(Array(chosen.blockedPoints.enumerated()), id: \.offset) { _, point in
                        Annotation("", coordinate: point) {
                            HazardBadge(text: "막힘", tint: .red)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                if let origin = plan.origin {
                    Annotation("", coordinate: origin) {
                        Circle().fill(.green).frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                            .shadow(radius: 2)
                    }
                    .annotationTitles(.hidden)
                }
                if let destination = plan.destination {
                    Annotation("", coordinate: destination) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, .red)
                            .shadow(radius: 2)
                    }
                    .annotationTitles(.hidden)
                }

                // Entrances nobody has checked. Hollow and grey: this is a
                // question, not a finding, and it must never read as "blocked".
                ForEach(shown.uncheckedExits ? uncheckedExits : []) { exit in
                    Annotation("", coordinate: exit.coordinate) {
                        Button {
                            draft = BlockageDraft(coordinate: exit.coordinate,
                                                  placeName: exit.label)
                            showReportSheet = true
                        } label: {
                            Image(systemName: "questionmark")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .background(.background.opacity(0.9), in: Circle())
                                .overlay(Circle().strokeBorder(.secondary.opacity(0.6),
                                                               style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])))
                        }
                        .buttonStyle(.plain)
                    }
                    .annotationTitles(.hidden)
                }

                // Blockages last, so a pin is never buried under a road line.
                // A blocked spot is the one thing on this map you cannot walk
                // around by accident.
                ForEach(shown.blockages ? blockages : []) { blockage in
                    if let detour = blockage.detourCoordinate {
                        // Straight and dashed on purpose: it points at where to
                        // go, and must not be mistaken for a route to follow.
                        MapPolyline(coordinates: [blockage.coordinate, detour])
                            .stroke(.teal.opacity(0.8),
                                    style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 7]))

                        Annotation("", coordinate: detour) {
                            Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.footnote)
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(.teal, in: Circle())
                        }
                        .annotationTitles(.hidden)
                    }

                    Annotation("", coordinate: blockage.coordinate) {
                        Button { selectedBlockage = blockage } label: {
                            BlockagePin(blockage: blockage)
                        }
                        .buttonStyle(.plain)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .onMapCameraChange(frequency: .onEnd) { ctx in
                visibleCenter = ctx.region.center
                outsideSeoul = !GeoUtils.isInSeoul(ctx.region.center)
                // Padded past the edges: fetching exactly the visible rect cuts
                // roads off at the screen border and re-cuts them on every pan.
                slope = SlopeRoads.shared.coverage(in: ctx.region.padded(by: 1.3))
                refreshUncheckedExits(in: ctx.region)
                Task { await sync.loadArea(around: ctx.region.center) }
            }
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { mapSize = geo.size }
                        .onChange(of: geo.size) { _, size in mapSize = size }
                    if placing != nil {
                        crosshair.position(x: geo.size.width / 2, y: geo.size.height / 2)
                    }
                }
                .allowsHitTesting(false)
            }
            .safeAreaInset(edge: .bottom) { bottomBar(proxy) }
            .overlay(alignment: .top) { banner }
            .navigationTitle("유모차길")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selected) { segment in
                SegmentDetailScreen(segment: segment)
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $selectedBlockage) { blockage in
                BlockageDetailScreen(blockage: blockage)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showLayerSheet) {
                MapLayerSheet(layers: layers)
                    .presentationDetents([.medium])
            }
            .sheet(isPresented: $showReportSheet) {
                if let draft {
                    BlockageReportSheet(
                        draft: Binding(get: { draft }, set: { self.draft = $0 }),
                        onPickDetour: {
                            // Out to the map and back. The draft outlives the
                            // sheet, so nothing typed so far is lost.
                            showReportSheet = false
                            placing = .detour
                        },
                        onSave: saveDraft
                    )
                }
            }
            .fullScreenCover(isPresented: $showRecorder) {
                RecordingScreen()
            }
            .fullScreenCover(isPresented: $showAR) {
                if case .ready(let stroller, let nav) = routeResult {
                    ARGuidanceScreen(route: routeChoice == .nav ? (nav ?? stroller) : stroller,
                                     destinationLabel: plan.destinationLabel)
                }
            }
            .task {
                // Without this the blue dot never appears and the location
                // button does nothing — recording was the only thing that ever
                // asked, and by then the user has already looked for themselves.
                locationAuthority.requestIfNeeded()
                centerOnUser()
                await sync.drainOutbox()
            }
            .onChange(of: locationAuthority.fix) { _, _ in
                centerOnUser()
            }
            }
        }
    }

    /// Centers the map on the user the first time a real fix arrives — an
    /// explicit region rather than `.userLocation(fallback:)`, which falls back
    /// to Seoul and only drifts toward the user afterwards.
    ///
    /// Once only: later fixes must not yank the map out from under someone who
    /// has panned away. The location button is there for going back.
    private func centerOnUser() {
        guard !hasCenteredOnUser, let fix = locationAuthority.fix else { return }
        hasCenteredOnUser = true
        camera = .region(MKCoordinateRegion(center: fix.coordinate,
                                            span: Self.seoulFallback.span))
    }

    // MARK: - Placing a point

    /// Sits dead centre and does not move. Whatever is under it is the point.
    @ViewBuilder
    private var crosshair: some View {
        if let placing {
            ZStack {
                Circle()
                    .strokeBorder(placing.tint, lineWidth: 2)
                    .background(Circle().fill(placing.tint.opacity(0.15)))
                    .frame(width: 34, height: 34)
                Image(systemName: placing.symbol)
                    .font(.footnote)
                    .foregroundStyle(placing.tint)
            }
            .shadow(radius: 2)
            .allowsHitTesting(false)
        }
    }

    private func placementBar(_ placing: Placement, _ proxy: MapProxy) -> some View {
        VStack(spacing: 10) {
            Text(placing.title)
                .font(.subheadline.weight(.medium))
            Text("지도를 움직여 맞춰주세요")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("취소") { cancelPlacement() }
                    .buttonStyle(.bordered)
                Button("여기로 정하기") { confirmPlacement(proxy) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    /// The point under the crosshair, converted from the crosshair's own screen
    /// position rather than read off the camera. Falls back to the region centre
    /// only if the conversion fails, which means the map has no layout yet.
    private func confirmPlacement(_ proxy: MapProxy) {
        let middle = CGPoint(x: mapSize.width / 2, y: mapSize.height / 2)
        let coordinate = proxy.convert(middle, from: .local) ?? visibleCenter

        switch placing {
        case .blockage:
            draft = BlockageDraft(coordinate: coordinate)
            showReportSheet = true
        case .detour:
            draft?.detour = coordinate
            showReportSheet = true
        case .origin:
            plan.origin = coordinate
            plan.originLabel = label(for: coordinate, fallback: "지도에서 고른 곳")
            findRoute()
        case .destination:
            plan.destination = coordinate
            plan.destinationLabel = label(for: coordinate, fallback: "지도에서 고른 곳")
            findRoute()
        case nil:
            break
        }
        placing = nil
    }

    /// Names a picked point after the nearest subway exit when there is one
    /// close by — "삼성역 5번 출구" beats "지도에서 고른 곳" in a route summary.
    private func label(for coordinate: CLLocationCoordinate2D, fallback: String) -> String {
        StationExits.shared.nearest(to: coordinate, within: 80)?.exit.label ?? fallback
    }

    /// Runs both searches and keeps whichever the router came back with.
    /// Blockages that people have reported as still there are handed in as
    /// places to route around; resolved ones are not.
    private func findRoute() {
        guard let origin = plan.origin, let destination = plan.destination else {
            routeResult = nil
            return
        }
        let avoid = blockages
            .filter { !$0.looksResolved }
            .map(\.coordinate)
        routeResult = RouteGraph.shared.route(from: origin, to: destination, avoiding: avoid)
        routeChoice = .stroller
        // A result replaces the form. Anything other than a usable route leaves
        // the fields up, because the next thing to do is change one of them.
        if case .ready = routeResult { editingPlan = false }
        fitCameraToRoute()
    }

    /// Pulls the camera back to hold the whole comparison. Without this the
    /// interesting part — where the two routes part company — is usually off
    /// screen, and the numbers in the card are the only thing you can see.
    private func fitCameraToRoute() {
        guard case .ready(let stroller, let nav) = routeResult else { return }
        var points = stroller.coordinates
        if let nav { points += nav.coordinates }
        guard let first = points.first else { return }

        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for p in points {
            minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
            minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
        }
        camera = .region(MKCoordinateRegion(
            center: .init(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
            span: .init(latitudeDelta: max(0.004, (maxLat - minLat) * 1.6),
                        longitudeDelta: max(0.004, (maxLon - minLon) * 1.6))))
    }

    private func clearRoute() {
        plan = RoutePlan()
        routeResult = nil
        routing = false
        placing = nil
        routeChoice = .stroller
        editingPlan = true
    }

    /// Cancelling the detour returns to the form rather than throwing the report
    /// away — backing out of a sub-step is not backing out of the report.
    private func cancelPlacement() {
        switch placing {
        case .detour where draft != nil:
            showReportSheet = true
        case .origin, .destination:
            break                       // the route panel is still there behind it
        default:
            draft = nil
        }
        placing = nil
    }

    private func saveDraft() {
        guard let draft else { return }
        sync.createBlockage(
            at: draft.coordinate,
            placeName: draft.placeName,
            barriers: Array(draft.barriers),
            stepCount: draft.stepCount,
            note: draft.note,
            photoPaths: draft.photoPaths,
            detour: draft.detour,
            detourMinutes: draft.detourMinutes,
            detourNote: draft.detourNote.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        self.draft = nil
    }

    /// The tip lives down here rather than in the top overlay: up there it sat
    /// across the map's own controls, and it has no reason to fight them.
    private func bottomBar(_ proxy: MapProxy) -> some View {
        VStack(spacing: 10) {
            // Placing a point takes over the bottom bar entirely: everything else
            // down here is a way to start something new, and starting something
            // new mid-placement is how you lose a half-written report.
            if let placing {
                placementBar(placing, proxy)
            } else if routing {
                if let routeResult {
                    RouteResultCard(result: routeResult,
                                    choice: $routeChoice,
                                    onStartAR: { showAR = true },
                                    onEdit: { editingPlan = true }) { clearRoute() }
                }
                if editingPlan {
                RoutePanel(
                    plan: plan,
                    hasLocation: locationAuthority.fix != nil,
                    onPickOrigin: { placing = .origin },
                    onUseMyLocation: {
                        guard let fix = locationAuthority.fix else { return }
                        plan.origin = fix.coordinate
                        plan.originLabel = "내 위치"
                        findRoute()
                    },
                    onPickDestination: { placing = .destination },
                    onSwap: {
                        var next = plan
                        next.origin = plan.destination
                        next.originLabel = plan.destinationLabel
                        next.destination = plan.origin
                        next.destinationLabel = plan.originLabel
                        plan = next
                        findRoute()
                    },
                    onClose: { clearRoute() }
                )
                }
            } else {
                // Not dismissible, unlike the tip: it's the only way back to the
                // blue dot once permission has been refused.
                if locationAuthority.isDenied { locationDeniedRow }

                if let tip = LocalOnlyModeTip(sync.cloudStatus) {
                    TipView(tip)
                        .tipBackground(.thinMaterial)
                }
                controlRow
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .animation(.easeInOut(duration: 0.2), value: placing)
    }

    private var locationDeniedRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "location.slash")
                .foregroundStyle(.secondary)
            Text("내 위치를 보려면 위치 접근을 허용해주세요.")
                .font(.caption)
            Spacer(minLength: 8)
            Button("설정 열기") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var controlRow: some View {
        HStack(alignment: .bottom, spacing: 12) {
            Legend(shown: shown)
            Spacer()
            VStack(alignment: .trailing, spacing: 10) {
                layerButton
                Button {
                    routing = true
                    RouteGraph.shared.loadIfNeeded()
                    if plan.origin == nil, let fix = locationAuthority.fix {
                        plan.origin = fix.coordinate
                        plan.originLabel = "내 위치"
                    }
                } label: {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.subheadline)
                        .frame(width: 40, height: 40)
                        .background(.thinMaterial, in: Circle())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("길찾기")
                // Reporting a blockage is the one contribution you can make
                // without walking anywhere, so it sits beside recording rather
                // than inside it.
                Button {
                    placing = .blockage
                } label: {
                    Label("여기 막혀요", systemImage: "xmark.octagon.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .clipShape(Capsule())

                Button {
                    showRecorder = true
                } label: {
                    Label("길 기록하기", systemImage: "figure.walk")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
            }
        }
    }

    /// One button instead of a wall of legend. A dot marks the case where the
    /// map is showing more than the two "you can't get through" layers, because
    /// that is when what's on screen stops being self-explanatory.
    private var layerButton: some View {
        Button {
            showLayerSheet = true
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.subheadline)
                .frame(width: 40, height: 40)
                .background(.thinMaterial, in: Circle())
                .foregroundStyle(Color.accentColor)
                .overlay(alignment: .topTrailing) {
                    if shown.showsOptional {
                        Circle().fill(Color.accentColor)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("지도에 표시할 것 고르기")
    }

    @ViewBuilder
    private var banner: some View {
        VStack(spacing: 6) {
            if outsideSeoul && !seoulNoticeDismissed {
                BannerLabel(text: "지금은 서울부터 채우는 중이에요. 여기서도 기록은 저장돼요.",
                            symbol: "map") {
                    seoulNoticeDismissed = true
                }
            }
            // Only while the layer is on: if it's off, the absence of colour is
            // the user's own doing and needs no explanation.
            if shown.impassableRoads || shown.hardRoads, case .zoomIn = slope {
                BannerLabel(text: "경사가 급한 길을 보려면 지도를 확대해주세요.",
                            symbol: "plus.magnifyingglass")
            }
            // Only when there is something to wait *for*. In local-only mode
            // nothing will ever upload, and "waiting to upload" then reads as a
            // task the user is supposed to finish — which is exactly the
            // confusion it caused. The TipKit notice already explains that mode.
            if sync.pendingCount > 0, sync.cloudStatus == .available {
                BannerLabel(text: "\(sync.pendingCount)건 올리는 중",
                            symbol: "arrow.up.circle")
            }
            if let error = sync.lastError {
                BannerLabel(text: error, symbol: "exclamationmark.circle")
            }
        }
        .padding(.top, 4)
        .animation(.default, value: sync.pendingCount)
    }

    private func color(for segment: LocalSegment) -> Color {
        switch segment.passability {
        case .easy:    return .green
        case .caution: return .orange
        case .blocked: return .red
        }
    }
}

/// A reported blockage on the map.
///
/// Three states, and they have to be told apart at a glance while walking:
/// confirmed by more than one person, reported once and not yet checked, and
/// reported fixed. The last one stays on the map struck through — "this used to
/// be blocked" is worth knowing, and removing it invites the same report again.
private struct BlockagePin: View {
    let blockage: LocalBlockage

    var body: some View {
        ZStack {
            Circle()
                .fill(blockage.looksResolved ? Color.green : .red)
                .frame(width: 30, height: 30)
                .opacity(blockage.isStale && !blockage.looksResolved ? 0.55 : 1)
            Circle()
                .strokeBorder(.white, lineWidth: blockage.isCorroborated ? 3 : 1.5)
                .frame(width: 30, height: 30)
            Image(systemName: blockage.looksResolved
                  ? "checkmark"
                  : (blockage.barriers.first?.symbol ?? "xmark"))
                .font(.caption.bold())
                .foregroundStyle(.white)
        }
        .shadow(radius: 2)
    }
}

private extension MKCoordinateRegion {
    func padded(by factor: Double) -> MKCoordinateRegion {
        MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: span.latitudeDelta * factor,
                                   longitudeDelta: span.longitudeDelta * factor)
        )
    }
}

private struct BannerLabel: View {
    let text: String
    let symbol: String
    /// Nil for banners that report live state and go away on their own.
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Label(text, systemImage: symbol)
                .font(.caption)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("안내 닫기")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.thinMaterial, in: Capsule())
        .padding(.horizontal)
    }
}

/// Only what is actually on screen. The legend used to list ten things
/// regardless, which made it furniture rather than a key.
private struct Legend: View {
    let shown: MapLayers

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if shown.blockages {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                    Text("막힌 곳").font(.caption2)
                }
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Circle().fill(.teal).frame(width: 2.5, height: 2.5)
                        Circle().fill(.teal).frame(width: 2.5, height: 2.5)
                        Circle().fill(.teal).frame(width: 2.5, height: 2.5)
                    }
                    .frame(width: 14, alignment: .leading)
                    Text("돌아가는 길").font(.caption2)
                }
            }

            ForEach(slopeBands, id: \.self) { band in
                HStack(spacing: 6) {
                    Capsule().fill(band.tint).frame(width: 14, height: band.width * 0.7)
                    Text(band.legend).font(.caption2)
                }
            }

            if shown.walkedSegments {
                Divider().padding(.vertical, 2)
                row(.green, "무난")
                row(.orange, "주의")
                row(.red, "막힘")
                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Capsule().fill(.secondary).frame(width: 5, height: 3)
                        Capsule().fill(.secondary).frame(width: 5, height: 3)
                    }
                    .frame(width: 14, alignment: .leading)
                    Text("확인 대기").font(.caption2)
                }
            }

            if shown.uncheckedExits {
                HStack(spacing: 6) {
                    Circle().strokeBorder(.secondary.opacity(0.6),
                                          style: StrokeStyle(lineWidth: 1.2, dash: [1.5, 1.5]))
                        .frame(width: 10, height: 10)
                    Text("확인 안 된 출구").font(.caption2)
                }
            }
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var slopeBands: [SlopeRoads.Band] {
        SlopeRoads.Band.legendOrder.filter { band in
            band == .impassable ? shown.impassableRoads : shown.hardRoads
        }
    }

    private func row(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 14, height: 3)
            Text(label).font(.caption2)
        }
    }
}


// MARK: - Slope colours
//
// Deliberately a different family from the segment lines: green/orange/red is
// what people reported after walking, and this is only what the ground does to
// the road. Earth tones, translucent, and laid down first so a walked segment
// always reads on top. Width carries the same message as colour — the steeper
// it gets, the heavier the line — so it survives being read in grey.
extension SlopeRoads.Band {

    /// Spelled out rather than `CaseIterable`: synthesis only happens in the
    /// enum's own file, and the ordering here is the legend's, gentlest first.
    static let legendOrder: [SlopeRoads.Band] = [.hard, .veryHard, .impassable]

    var tint: Color {
        switch self {
        case .hard:       return Color(red: 0.85, green: 0.62, blue: 0.16).opacity(0.70)
        case .veryHard:   return Color(red: 0.80, green: 0.34, blue: 0.10).opacity(0.80)
        case .impassable: return Color(red: 0.55, green: 0.07, blue: 0.18).opacity(0.88)
        }
    }

    var width: CGFloat {
        switch self {
        case .hard:       return 5
        case .veryHard:   return 7
        case .impassable: return 9
        }
    }

    var legend: String {
        switch self {
        case .hard:       return "8–15% 힘듦"
        case .veryHard:   return "15–25% 매우 힘듦"
        case .impassable: return "25%+ 못 감"
        }
    }
}
