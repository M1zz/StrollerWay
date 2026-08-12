import Foundation
import CoreLocation
import MapKit

/// Walking directions that know about hills.
///
/// Apple's walking directions will route a stroller down twelve steps without
/// mentioning it, because to them a footway is a footway. This runs A* over
/// Seoul's own walking network, where every edge carries the worst grade you
/// will meet on it, and pays for slope in the cost function. Reported blockages
/// are folded in at query time, so a route bends around the steps somebody
/// logged this morning.
///
/// Built by `Tools/build_route_graph.py`: 292,064 nodes, 398,245 edges,
/// 22,250 km of road.
@MainActor
final class RouteGraph {

    static let shared = RouteGraph()

    struct Route {
        let coordinates: [CLLocationCoordinate2D]
        let metres: Double
        /// The steepest stretch anywhere on it — the number that decides whether
        /// this route is possible, not the average.
        let maxGrade: Int
        /// How much of it is 8% or worse.
        let steepMetres: Double
        let minutes: Int
        /// How many reported blockages it walks straight through.
        let blockagesCrossed: Int
        /// Where the worst climb is, so the map can point at it. Nil on a route
        /// with nothing worth warning about.
        let worstPoint: CLLocationCoordinate2D?
        /// Where it runs into reported blockages.
        let blockedPoints: [CLLocationCoordinate2D]

        /// Whether a stroller can actually be pushed along it. This is the whole
        /// promise of the app, so it is a property of the route and not a
        /// judgement left to whoever reads the numbers.
        var isStrollerPassable: Bool { maxGrade < 25 && blockagesCrossed == 0 }
    }

    enum Result {
        /// `stroller` is the best route a pram can take; `nav` is what an
        /// ordinary walking app would hand you, kept for comparison and nil when
        /// the two came out the same. When `stroller.isStrollerPassable` is
        /// false there was no passable route at all and this is the least bad
        /// one — the card says so rather than pretending.
        case ready(stroller: Route, nav: Route?)
        /// Start or finish is not on the bundled network (outside Seoul, or in
        /// the middle of a park).
        case offNetwork
        /// Reachable in principle, but not within the search budget.
        case tooFar
        case unavailable
    }

    // MARK: - Storage
    //
    // The file stays memory-mapped and records are read from it directly. At
    // 15 MB, inflating 398,245 edges into Swift structs would cost more memory
    // than the whole rest of the app.

    private var data: Data?
    private var nodeCount = 0
    private var edgeCount = 0
    private var nodesAt = 0
    private var edgesAt = 0
    private var geomAt = 0

    /// Adjacency in compressed-sparse-row form: `edgesOf[start[n] ..< start[n+1]]`
    /// are the edges touching node `n`. Built once at load.
    private var rowStart: [Int32] = []
    private var rowEdges: [Int32] = []

    /// Node lookup grid, ~200 m cells.
    private var grid: [Int64: [Int32]] = [:]
    private static let cell = 0.002

    private(set) var isLoaded = false

    private init() {}

    /// Deferred: 15 MB and a 400,000-edge index is not something to pay for on
    /// launch when most sessions never ask for directions.
    func loadIfNeeded() {
        guard !isLoaded, data == nil else { return }
        guard let url = Bundle.main.url(forResource: "seoul_route_graph", withExtension: "bin"),
              let mapped = try? Data(contentsOf: url, options: .mappedIfSafe),
              mapped.count >= 17,
              mapped.prefix(4) == Data("SWRG".utf8)
        else { return }

        mapped.withUnsafeBytes { raw in
            nodeCount = Int(raw.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
            edgeCount = Int(raw.loadUnaligned(fromByteOffset: 9, as: UInt32.self))
            let geomBytes = Int(raw.loadUnaligned(fromByteOffset: 13, as: UInt32.self))

            nodesAt = 17
            edgesAt = nodesAt + nodeCount * 8
            geomAt = edgesAt + edgeCount * 17
            guard geomAt + geomBytes <= raw.count else { nodeCount = 0; return }

            // CSR: count, then fill.
            var counts = [Int32](repeating: 0, count: nodeCount + 1)
            for e in 0..<edgeCount {
                let at = edgesAt + e * 17
                counts[Int(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))] += 1
                counts[Int(raw.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self))] += 1
            }
            rowStart = [Int32](repeating: 0, count: nodeCount + 1)
            var running: Int32 = 0
            for n in 0..<nodeCount {
                rowStart[n] = running
                running += counts[n]
            }
            rowStart[nodeCount] = running

            var cursor = rowStart
            rowEdges = [Int32](repeating: 0, count: Int(running))
            for e in 0..<edgeCount {
                let at = edgesAt + e * 17
                let a = Int(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                let b = Int(raw.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self))
                rowEdges[Int(cursor[a])] = Int32(e); cursor[a] += 1
                rowEdges[Int(cursor[b])] = Int32(e); cursor[b] += 1
            }

            for n in 0..<nodeCount {
                let c = node(n, raw)
                grid[Self.gridKey(c), default: []].append(Int32(n))
            }
        }

        guard nodeCount > 0 else { return }
        data = mapped
        isLoaded = true
    }

    // MARK: - Record access

    private func node(_ index: Int, _ raw: UnsafeRawBufferPointer) -> CLLocationCoordinate2D {
        let at = nodesAt + index * 8
        return .init(latitude: Double(raw.loadUnaligned(fromByteOffset: at, as: Int32.self)) * 1e-7,
                     longitude: Double(raw.loadUnaligned(fromByteOffset: at + 4, as: Int32.self)) * 1e-7)
    }

    private struct Edge {
        let a: Int32, b: Int32
        let metres: Double
        let grade: Int
        let geomOffset: Int
        let points: Int
    }

    private func edge(_ index: Int, _ raw: UnsafeRawBufferPointer) -> Edge {
        let at = edgesAt + index * 17
        return Edge(a: Int32(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)),
                    b: Int32(raw.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self)),
                    metres: Double(raw.loadUnaligned(fromByteOffset: at + 8, as: UInt16.self)),
                    grade: Int(raw.loadUnaligned(fromByteOffset: at + 10, as: UInt8.self)),
                    geomOffset: Int(raw.loadUnaligned(fromByteOffset: at + 11, as: UInt32.self)),
                    points: Int(raw.loadUnaligned(fromByteOffset: at + 15, as: UInt16.self)))
    }

    private func geometry(_ e: Edge, _ raw: UnsafeRawBufferPointer) -> [CLLocationCoordinate2D] {
        guard e.points > 0 else { return [] }
        var at = geomAt + e.geomOffset
        var lat = Int32(raw.loadUnaligned(fromByteOffset: at, as: Int32.self))
        var lon = Int32(raw.loadUnaligned(fromByteOffset: at + 4, as: Int32.self))
        at += 8
        var out: [CLLocationCoordinate2D] = [
            .init(latitude: Double(lat) * 1e-7, longitude: Double(lon) * 1e-7)
        ]
        for _ in 1..<e.points {
            lat &+= Int32(raw.loadUnaligned(fromByteOffset: at, as: Int16.self))
            lon &+= Int32(raw.loadUnaligned(fromByteOffset: at + 2, as: Int16.self))
            at += 4
            out.append(.init(latitude: Double(lat) * 1e-7, longitude: Double(lon) * 1e-7))
        }
        return out
    }

    // MARK: - Cost
    //
    // These multipliers are the app's opinion, and they are deliberately steep.
    // A stroller on a 20% ramp is not "a bit slower" — it is someone leaning
    // into the handlebar with both arms, and going 300 m around is worth it.

    private static func penalty(_ grade: Int) -> Double {
        switch grade {
        case ..<5:  return 1.0
        case ..<8:  return 1.4
        case ..<15: return 3.0
        case ..<25: return 8.0
        default:    return 60.0   // huge, but not infinite: sometimes there is no other way
        }
    }

    /// Reported blockages, as edges to stay off. Not infinite for the same
    /// reason: a hard block can make a destination unreachable, and "no route"
    /// helps nobody standing on a pavement.
    private static let blockedPenalty = 80.0

    // MARK: - Query

    func route(from origin: CLLocationCoordinate2D,
               to destination: CLLocationCoordinate2D,
               avoiding blockages: [CLLocationCoordinate2D] = []) -> Result {
        loadIfNeeded()
        guard isLoaded, let data else { return .unavailable }

        return data.withUnsafeBytes { raw -> Result in
            guard let start = nearestNode(to: origin, raw),
                  let goal = nearestNode(to: destination, raw)
            else { return .offNetwork }
            guard start != goal else { return .offNetwork }

            let blocked = blockedEdges(near: blockages, raw)

            // First ask for a route that is actually passable — 25%+ and
            // reported blockages are forbidden outright, not merely expensive.
            // Only if no such route exists do we fall back to the penalised
            // search, and then the card has to admit there wasn't one.
            let strict = search(start, goal, raw, blocked: blocked,
                                useSlope: true, forbidImpassable: true)
            let chosen = strict ?? search(start, goal, raw, blocked: blocked,
                                          useSlope: true, forbidImpassable: false)
            guard let chosen else { return .tooFar }

            let shortest = search(start, goal, raw, blocked: [],
                                  useSlope: false, forbidImpassable: false)

            let stroller = describe(chosen, raw, blocked: blocked)
            guard let shortest, shortest != chosen else {
                return .ready(stroller: stroller, nav: nil)
            }
            return .ready(stroller: stroller, nav: describe(shortest, raw, blocked: blocked))
        }
    }

    // MARK: - A*

    /// Caps how far A* will look. 250,000 pops covers any walk across a district
    /// and stops a mistyped destination from spinning the phone.
    private static let budget = 250_000

    private func search(_ start: Int, _ goal: Int, _ raw: UnsafeRawBufferPointer,
                        blocked: Set<Int32>, useSlope: Bool,
                        forbidImpassable: Bool) -> [Int32]? {
        let goalPoint = node(goal, raw)

        var best = [Double](repeating: .infinity, count: nodeCount)
        var cameFromEdge = [Int32](repeating: -1, count: nodeCount)
        var closed = [Bool](repeating: false, count: nodeCount)
        var heap = Heap()

        best[start] = 0
        heap.push(node: Int32(start), priority: 0)

        var pops = 0
        while let current = heap.pop() {
            let n = Int(current)
            if closed[n] { continue }
            closed[n] = true
            if n == goal { break }
            pops += 1
            if pops > Self.budget { return nil }

            for slot in Int(rowStart[n])..<Int(rowStart[n + 1]) {
                let eid = rowEdges[slot]
                let e = edge(Int(eid), raw)
                let other = Int(e.a) == n ? Int(e.b) : Int(e.a)
                if closed[other] { continue }

                if forbidImpassable, e.grade >= 25 || blocked.contains(eid) { continue }

                var cost = e.metres
                if useSlope {
                    cost *= Self.penalty(e.grade)
                    if blocked.contains(eid) { cost *= Self.blockedPenalty }
                }
                let tentative = best[n] + cost
                guard tentative < best[other] else { continue }
                best[other] = tentative
                cameFromEdge[other] = eid
                let h = distance(node(other, raw), goalPoint)
                heap.push(node: Int32(other), priority: tentative + h)
            }
        }

        guard best[goal].isFinite else { return nil }

        var path: [Int32] = []
        var at = goal
        while at != start {
            let eid = cameFromEdge[at]
            guard eid >= 0 else { return nil }
            path.append(eid)
            let e = edge(Int(eid), raw)
            at = Int(e.a) == at ? Int(e.b) : Int(e.a)
        }
        return path.reversed()
    }

    private func describe(_ path: [Int32], _ raw: UnsafeRawBufferPointer,
                          blocked: Set<Int32>) -> Route {
        var coords: [CLLocationCoordinate2D] = []
        var metres = 0.0
        var steep = 0.0
        var worst = 0
        var minutes = 0.0
        var crossed = 0
        var worstAt: CLLocationCoordinate2D?
        var blockedAt: [CLLocationCoordinate2D] = []

        for (i, eid) in path.enumerated() {
            let e = edge(Int(eid), raw)
            var pts = geometry(e, raw)

            // Edges are undirected; flip the ones that run against travel so the
            // drawn line doesn't zigzag back on itself at every junction.
            if i > 0, let last = coords.last, let first = pts.first,
               distance(last, first) > distance(last, pts.last ?? first) {
                pts.reverse()
            }
            if i > 0, !pts.isEmpty { pts.removeFirst() }
            coords.append(contentsOf: pts)

            metres += e.metres
            let middle = pts[safe: pts.count / 2] ?? coords.last
            if e.grade > worst {
                worst = e.grade
                if e.grade >= 8 { worstAt = middle }
            }
            if blocked.contains(eid) {
                crossed += 1
                if let middle { blockedAt.append(middle) }
            }
            if e.grade >= 8 { steep += e.metres }
            // 4 km/h on the flat, 2.5 km/h once it bites.
            minutes += e.metres / (e.grade >= 8 ? 41.7 : 66.7)
        }

        return Route(coordinates: coords, metres: metres, maxGrade: worst,
                     steepMetres: steep, minutes: Int(minutes.rounded()),
                     blockagesCrossed: crossed, worstPoint: worstAt,
                     blockedPoints: blockedAt)
    }

    // MARK: - Spatial helpers

    private static func gridKey(_ c: CLLocationCoordinate2D) -> Int64 {
        let x = Int64((c.longitude / cell).rounded(.down))
        let y = Int64((c.latitude / cell).rounded(.down))
        return x &* 1_000_000 &+ y
    }

    /// Nearest graph node, searching outward a ring at a time. 300 m is the
    /// giving-up point: further than that and the pin isn't on a street.
    private func nearestNode(to c: CLLocationCoordinate2D, _ raw: UnsafeRawBufferPointer) -> Int? {
        var found: (Int, Double)?
        for ring in 0...2 {
            for dx in -ring...ring {
                for dy in -ring...ring {
                    guard max(abs(dx), abs(dy)) == ring else { continue }
                    let key = Self.gridKey(.init(latitude: c.latitude + Double(dy) * Self.cell,
                                                 longitude: c.longitude + Double(dx) * Self.cell))
                    for n in grid[key] ?? [] {
                        let d = distance(node(Int(n), raw), c)
                        if found == nil || d < found!.1 { found = (Int(n), d) }
                    }
                }
            }
            if let found, found.1 <= Self.cell * 111_000 { return found.0 }
        }
        guard let found, found.1 <= 300 else { return nil }
        return found.0
    }

    private func blockedEdges(near blockages: [CLLocationCoordinate2D],
                              _ raw: UnsafeRawBufferPointer) -> Set<Int32> {
        guard !blockages.isEmpty else { return [] }
        var out: Set<Int32> = []
        for b in blockages {
            let key = Self.gridKey(b)
            for dx in -1...1 {
                for dy in -1...1 {
                    let k = Self.gridKey(.init(latitude: b.latitude + Double(dy) * Self.cell,
                                               longitude: b.longitude + Double(dx) * Self.cell))
                    _ = key
                    for n in grid[k] ?? [] where distance(node(Int(n), raw), b) <= 30 {
                        for slot in Int(rowStart[Int(n)])..<Int(rowStart[Int(n) + 1]) {
                            out.insert(rowEdges[slot])
                        }
                    }
                }
            }
        }
        return out
    }

    private func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (a.latitude - b.latitude) * 111_132
        let dLon = (a.longitude - b.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }
}

/// A plain binary heap. `Set`-backed priority queues and repeated `sort()` both
/// showed up as the whole cost of a search; this is the boring fast thing.
private struct Heap {
    private var nodes: [Int32] = []
    private var priorities: [Double] = []

    mutating func push(node: Int32, priority: Double) {
        nodes.append(node)
        priorities.append(priority)
        var i = nodes.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard priorities[i] < priorities[parent] else { break }
            nodes.swapAt(i, parent)
            priorities.swapAt(i, parent)
            i = parent
        }
    }

    mutating func pop() -> Int32? {
        guard let top = nodes.first else { return nil }
        let last = nodes.count - 1
        nodes.swapAt(0, last)
        priorities.swapAt(0, last)
        nodes.removeLast()
        priorities.removeLast()

        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var smallest = i
            if l < nodes.count, priorities[l] < priorities[smallest] { smallest = l }
            if r < nodes.count, priorities[r] < priorities[smallest] { smallest = r }
            if smallest == i { break }
            nodes.swapAt(i, smallest)
            priorities.swapAt(i, smallest)
            i = smallest
        }
        return top
    }
}
