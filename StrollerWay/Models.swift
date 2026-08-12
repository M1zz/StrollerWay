import Foundation
import CoreLocation
import SwiftData

// MARK: - Domain enums

/// How passable a walked segment is with a stroller.
enum Passability: String, Codable, CaseIterable, Sendable {
    case easy      // roll straight through
    case caution   // passable, but needs care or effort
    case blocked   // not passable — must detour

    var label: String {
        switch self {
        case .easy:    return "무난해요"
        case .caution: return "조심하세요"
        case .blocked: return "못 지나가요"
        }
    }

    /// Sort weight used when several versions/opinions disagree.
    var severity: Int {
        switch self {
        case .easy: return 0
        case .caution: return 1
        case .blocked: return 2
        }
    }
}

/// Concrete, observable obstacles. Deliberately factual ("3 steps"), never a verdict.
/// Mirrors the OSM tag vocabulary so the data can be exported upstream later.
enum Barrier: String, Codable, CaseIterable, Sendable, Identifiable {
    case steps            // highway=steps
    case steepSlope       // incline=*
    case narrow           // width<0.9m
    case curbNoRamp       // kerb=raised
    case brokenSurface    // smoothness=bad
    case roughPaving      // surface=sett / cobblestone
    case bollard          // barrier=bollard
    case parkedObstacle   // cars/bikes/signage habitually blocking
    case noCrossingSignal // crossing without signal
    case elevatorOnly     // level change only via elevator
    case stairsOverpass   // pedestrian overpass with stairs

    var id: String { rawValue }

    var label: String {
        switch self {
        case .steps:            return "계단"
        case .steepSlope:       return "급경사"
        case .narrow:           return "폭이 좁음"
        case .curbNoRamp:       return "턱 (경사로 없음)"
        case .brokenSurface:    return "노면 파손"
        case .roughPaving:      return "울퉁불퉁한 포장"
        case .bollard:          return "볼라드"
        case .parkedObstacle:   return "상시 주차·적치"
        case .noCrossingSignal: return "신호 없는 횡단"
        case .elevatorOnly:     return "엘리베이터로만 이동"
        case .stairsOverpass:   return "육교(계단)"
        }
    }

    var symbol: String {
        switch self {
        case .steps, .stairsOverpass: return "stairs"
        case .steepSlope:             return "arrow.up.forward"
        case .narrow:                 return "arrow.left.and.right"
        case .curbNoRamp:             return "rectangle.compress.vertical"
        case .brokenSurface:          return "exclamationmark.triangle"
        case .roughPaving:            return "square.grid.3x3"
        case .bollard:                return "cylinder"
        case .parkedObstacle:         return "car.fill"
        case .noCrossingSignal:       return "figure.walk.motion"
        case .elevatorOnly:           return "arrow.up.and.down.square"
        }
    }
}

/// What someone says about an existing blockage report when they walk past it.
///
/// Deliberately only two answers. A blockage is a yes/no fact on the ground, and
/// the expensive part is not grading it — it's knowing whether it's still there.
enum BlockageVoteKind: String, Codable, CaseIterable, Sendable {
    case stillThere   // 아직 그대로예요
    case resolved     // 이제 지나갈 수 있어요

    var label: String {
        switch self {
        case .stillThere: return "아직 그대로예요"
        case .resolved:   return "이제 지나갈 수 있어요"
        }
    }

    var symbol: String {
        switch self {
        case .stillThere: return "hand.raised.fill"
        case .resolved:   return "checkmark.circle.fill"
        }
    }
}

enum FeedbackKind: String, Codable, Sendable {
    case helpful    // "이 길 도움이 됐어요"
    case needsWork  // "개선이 필요해요" (+ 개선안)

    var label: String {
        switch self {
        case .helpful:   return "도움이 됐어요"
        case .needsWork: return "개선이 필요해요"
        }
    }
}

enum SyncState: String, Codable, Sendable {
    case pending   // sitting in the outbox, waiting for network / iCloud
    case synced
    case failed
}

// MARK: - Coordinate payload

/// One recorded GPS fix. `alt` is *relative* barometric altitude (metres) from
/// CMAltimeter, not GPS altitude — GPS altitude is too noisy for grade.
struct Coord: Codable, Hashable, Sendable {
    var lat: Double
    var lon: Double
    var alt: Double?
    var t: TimeInterval

    var location: CLLocation { CLLocation(latitude: lat, longitude: lon) }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

extension Array where Element == Coord {
    var asData: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func decode(_ data: Data) -> [Coord] {
        (try? JSONDecoder().decode([Coord].self, from: data)) ?? []
    }
}

// MARK: - Local store (SwiftData)
//
// NOTE: SwiftData's own CloudKit integration syncs the *private* database only.
// Everything here is a purely local cache/outbox; the public-database traffic is
// hand-rolled in CloudKitService. Do not attach a CloudKit container to this
// ModelConfiguration.

@Model
final class LocalSegment {
    /// Also used verbatim as the CKRecord.ID recordName, so a record can be
    /// re-fetched deterministically from any device.
    @Attribute(.unique) var recordName: String

    var coordsData: Data
    var passabilityRaw: String
    var barrierRaws: [String]
    var note: String
    var photoPaths: [String]

    var lengthMeters: Double
    var maxGradePercent: Double?
    var centerLat: Double
    var centerLon: Double

    /// Version chain. An "edit" never mutates a record — it appends a new
    /// version pointing back at its parent, and clears `isCurrent` on the parent.
    var version: Int
    var parentRecordName: String?
    var isCurrent: Bool

    var authorID: String        // CKRecord.creatorUserRecordID.recordName
    var isMine: Bool
    var createdAt: Date
    var syncStateRaw: String

    // Cached, recomputed on detail open. Never authoritative.
    var helpfulCount: Int
    var needsWorkCount: Int

    init(recordName: String = UUID().uuidString,
         coords: [Coord],
         passability: Passability,
         barriers: [Barrier],
         note: String = "",
         photoPaths: [String] = [],
         lengthMeters: Double,
         maxGradePercent: Double? = nil,
         version: Int = 1,
         parentRecordName: String? = nil,
         isCurrent: Bool = true,
         authorID: String = "",
         isMine: Bool = true,
         createdAt: Date = .now,
         syncState: SyncState = .pending,
         helpfulCount: Int = 0,
         needsWorkCount: Int = 0) {
        self.recordName = recordName
        self.coordsData = coords.asData
        self.passabilityRaw = passability.rawValue
        self.barrierRaws = barriers.map(\.rawValue)
        self.note = note
        self.photoPaths = photoPaths
        self.lengthMeters = lengthMeters
        self.maxGradePercent = maxGradePercent
        let mid = coords[safe: coords.count / 2]
        self.centerLat = mid?.lat ?? 0
        self.centerLon = mid?.lon ?? 0
        self.version = version
        self.parentRecordName = parentRecordName
        self.isCurrent = isCurrent
        self.authorID = authorID
        self.isMine = isMine
        self.createdAt = createdAt
        self.syncStateRaw = syncState.rawValue
        self.helpfulCount = helpfulCount
        self.needsWorkCount = needsWorkCount
    }

    var coords: [Coord] { .decode(coordsData) }
    var passability: Passability { Passability(rawValue: passabilityRaw) ?? .caution }
    var barriers: [Barrier] { barrierRaws.compactMap(Barrier.init(rawValue:)) }
    var syncState: SyncState { SyncState(rawValue: syncStateRaw) ?? .pending }
    var center: CLLocation { CLLocation(latitude: centerLat, longitude: centerLon) }

    /// Displayed differently until a second person has confirmed it.
    var isCorroborated: Bool { helpfulCount >= 2 }
}

/// A single spot you cannot get a stroller through, and the way around it.
///
/// Separate from `LocalSegment` on purpose. A segment is a stretch you *walked*,
/// captured by GPS while moving; a blockage is a place you stopped at because you
/// couldn't go on. The 12 steps outside an exit are one point, not a path, and
/// nobody is going to walk a track to report them.
///
/// The detour is the substance. "There are steps here" is a complaint; "these
/// steps, and the lift two exits over, five minutes further" is directions. A
/// report without a way around it is still worth having, so the detour is
/// optional — but the UI asks for it every time.
@Model
final class LocalBlockage {
    /// Also used verbatim as the CKRecord.ID recordName.
    @Attribute(.unique) var recordName: String

    var lat: Double
    var lon: Double

    /// Free text for now — "삼성역 5번 출구". Once entrances are anchored this
    /// becomes a reference to one of them instead of a name someone typed.
    var placeName: String

    var barrierRaws: [String]
    /// Counted, not estimated. "12계단" is checkable by the next person; "계단
    /// 많음" is not.
    var stepCount: Int?
    var note: String
    var photoPaths: [String]

    // The way around. Absent when the reporter didn't know one.
    var detourLat: Double?
    var detourLon: Double?
    var detourMinutes: Int?
    var detourNote: String

    var authorID: String
    var isMine: Bool
    var createdAt: Date
    var syncStateRaw: String

    // Cached from votes. Never authoritative — recomputed on download.
    var stillThereCount: Int
    var resolvedCount: Int

    /// Ramps get built and roadworks end. A report nobody has confirmed in six
    /// months is shown as "needs checking", not as fact.
    static let staleAfter: TimeInterval = 60 * 60 * 24 * 182

    init(recordName: String = UUID().uuidString,
         coordinate: CLLocationCoordinate2D,
         placeName: String = "",
         barriers: [Barrier],
         stepCount: Int? = nil,
         note: String = "",
         photoPaths: [String] = [],
         detour: CLLocationCoordinate2D? = nil,
         detourMinutes: Int? = nil,
         detourNote: String = "",
         authorID: String = "",
         isMine: Bool = true,
         createdAt: Date = .now,
         syncState: SyncState = .pending,
         stillThereCount: Int = 0,
         resolvedCount: Int = 0) {
        self.recordName = recordName
        self.lat = coordinate.latitude
        self.lon = coordinate.longitude
        self.placeName = placeName
        self.barrierRaws = barriers.map(\.rawValue)
        self.stepCount = stepCount
        self.note = note
        self.photoPaths = photoPaths
        self.detourLat = detour?.latitude
        self.detourLon = detour?.longitude
        self.detourMinutes = detourMinutes
        self.detourNote = detourNote
        self.authorID = authorID
        self.isMine = isMine
        self.createdAt = createdAt
        self.syncStateRaw = syncState.rawValue
        self.stillThereCount = stillThereCount
        self.resolvedCount = resolvedCount
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var barriers: [Barrier] { barrierRaws.compactMap(Barrier.init(rawValue:)) }
    var syncState: SyncState { SyncState(rawValue: syncStateRaw) ?? .pending }

    var detourCoordinate: CLLocationCoordinate2D? {
        guard let detourLat, let detourLon else { return nil }
        return .init(latitude: detourLat, longitude: detourLon)
    }

    /// Shown differently until a second person has been there too.
    var isCorroborated: Bool { stillThereCount >= 1 }

    /// More people say it's fixed than say it's still there. Kept on the map,
    /// struck through, rather than deleted: "this used to be blocked" is worth
    /// knowing, and deleting it invites the same report again next week.
    var looksResolved: Bool { resolvedCount > stillThereCount }

    var isStale: Bool { Date.now.timeIntervalSince(createdAt) > Self.staleAfter }

    /// One line for the map callout: "계단 12칸" beats "계단".
    var headline: String {
        if let stepCount, barriers.contains(.steps) { return "계단 \(stepCount)칸" }
        return barriers.first?.label ?? "막힘"
    }
}

@Model
final class LocalBlockageVote {
    @Attribute(.unique) var recordName: String
    var blockageRecordName: String
    var kindRaw: String
    var note: String

    /// Duplicated from the blockage so votes can be fetched by area in one
    /// query, the same way feedback is.
    var lat: Double
    var lon: Double

    var authorID: String
    var isMine: Bool
    var createdAt: Date
    var syncStateRaw: String

    init(recordName: String = UUID().uuidString,
         blockageRecordName: String,
         kind: BlockageVoteKind,
         note: String = "",
         coordinate: CLLocationCoordinate2D,
         authorID: String = "",
         isMine: Bool = true,
         createdAt: Date = .now,
         syncState: SyncState = .pending) {
        self.recordName = recordName
        self.blockageRecordName = blockageRecordName
        self.kindRaw = kind.rawValue
        self.note = note
        self.lat = coordinate.latitude
        self.lon = coordinate.longitude
        self.authorID = authorID
        self.isMine = isMine
        self.createdAt = createdAt
        self.syncStateRaw = syncState.rawValue
    }

    var kind: BlockageVoteKind { BlockageVoteKind(rawValue: kindRaw) ?? .stillThere }
    var syncState: SyncState { SyncState(rawValue: syncStateRaw) ?? .pending }
}

@Model
final class LocalFeedback {
    @Attribute(.unique) var recordName: String
    var segmentRecordName: String
    var kindRaw: String
    var suggestion: String

    /// An improvement proposal can carry a concrete patch, so the segment author
    /// (or anyone) can apply it as a new version with one tap.
    var proposedPassabilityRaw: String?
    var proposedBarrierRaws: [String]

    var centerLat: Double
    var centerLon: Double
    var authorID: String
    var isMine: Bool
    var createdAt: Date
    var syncStateRaw: String
    var appliedInVersionRecordName: String?

    init(recordName: String = UUID().uuidString,
         segmentRecordName: String,
         kind: FeedbackKind,
         suggestion: String = "",
         proposedPassability: Passability? = nil,
         proposedBarriers: [Barrier] = [],
         center: CLLocationCoordinate2D,
         authorID: String = "",
         isMine: Bool = true,
         createdAt: Date = .now,
         syncState: SyncState = .pending) {
        self.recordName = recordName
        self.segmentRecordName = segmentRecordName
        self.kindRaw = kind.rawValue
        self.suggestion = suggestion
        self.proposedPassabilityRaw = proposedPassability?.rawValue
        self.proposedBarrierRaws = proposedBarriers.map(\.rawValue)
        self.centerLat = center.latitude
        self.centerLon = center.longitude
        self.authorID = authorID
        self.isMine = isMine
        self.createdAt = createdAt
        self.syncStateRaw = syncState.rawValue
    }

    var kind: FeedbackKind { FeedbackKind(rawValue: kindRaw) ?? .helpful }
    var proposedPassability: Passability? { proposedPassabilityRaw.flatMap(Passability.init(rawValue:)) }
    var proposedBarriers: [Barrier] { proposedBarrierRaws.compactMap(Barrier.init(rawValue:)) }
    var syncState: SyncState { SyncState(rawValue: syncStateRaw) ?? .pending }
    var hasPatch: Bool { proposedPassability != nil || !proposedBarriers.isEmpty }
}

/// Local-only. Author IDs the user has blocked — App Store guideline 1.2 requires
/// this alongside the report flow.
@Model
final class BlockedAuthor {
    @Attribute(.unique) var authorID: String
    var blockedAt: Date
    init(authorID: String, blockedAt: Date = .now) {
        self.authorID = authorID
        self.blockedAt = blockedAt
    }
}

// MARK: - Utilities

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
