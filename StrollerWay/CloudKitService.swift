import Foundation
import CloudKit
import CoreLocation

/// The whole backend. There is no server to run, deploy, patch or pay for —
/// CloudKit's *public* database is readable by everyone (including signed-out
/// users) and writable by anyone signed into iCloud. Apple charges the app's
/// public-database quota to the developer account, and that quota grows with
/// the user count, so a community map cannot bankrupt a solo dev.
///
/// The tradeoff to accept up front: iOS/macOS only, and no server-side logic.
/// Every rule below is therefore enforced by *data shape*, not by code Apple runs.
actor CloudKitService {

    static let shared = CloudKitService()

    static let containerID = "iCloud.club.strollerway"

    /// Whether the shared map is reachable right now. Anything other than
    /// `.available` means the app keeps working, writing to the local store only.
    enum Availability: Sendable, Equatable {
        case available
        case notProvisioned  // build isn't signed for CloudKit — no team, no container
        case noAccount       // no iCloud sign-in on this device
        case unreachable     // signed in, but CloudKit can't be reached
    }

    enum CloudError: LocalizedError {
        case unavailable
        var errorDescription: String? { "iCloud를 사용할 수 없어 기기에만 저장했어요." }
    }

    /// Built on first use, never at app launch: `CKContainer(identifier:)` traps
    /// when the container isn't in our entitlements, so the entitlement is
    /// checked first and the container simply stays nil when it's missing.
    private lazy var container: CKContainer? = {
        guard AppEntitlements.iCloudContainers.contains(Self.containerID) else { return nil }
        return CKContainer(identifier: Self.containerID)
    }()

    private func database() throws -> CKDatabase {
        guard let container else { throw CloudError.unavailable }
        return container.publicCloudDatabase
    }

    // MARK: - Schema constants
    // Field names are duplicated here rather than string-literalled at call sites,
    // because CloudKit schema mistakes only surface at runtime.

    enum RT {
        static let segment      = "Segment"
        static let feedback     = "Feedback"
        static let report       = "Report"
        static let blockage     = "Blockage"
        static let blockageVote = "BlockageVote"
    }

    /// Blockage fields. `at` must be QUERYABLE so the map can fetch by area, the
    /// same way segments do.
    enum BF {
        static let at         = "at"            // Location — QUERYABLE + SORTABLE
        static let placeName  = "placeName"     // String
        static let barriers   = "barriers"      // String List
        static let stepCount  = "stepCount"     // Int64
        static let note       = "note"          // String
        static let photos     = "photos"        // Asset List
        static let detour     = "detour"        // Location
        static let detourMin  = "detourMinutes" // Int64
        static let detourNote = "detourNote"    // String
        static let city       = "city"          // String — QUERYABLE ("seoul")
    }

    enum BVF {
        static let blockage = "blockageRecordName" // String — QUERYABLE
        static let kind     = "kind"               // String — QUERYABLE
        static let note     = "note"               // String
        static let at       = "at"                 // Location — QUERYABLE
    }

    enum SF {
        static let coords     = "coords"       // Bytes  (JSON [Coord])
        static let center     = "center"       // Location — QUERYABLE + SORTABLE
        static let passability = "passability" // String  — QUERYABLE
        static let barriers   = "barriers"     // String List
        static let note       = "note"         // String
        static let photos     = "photos"       // Asset List
        static let length     = "lengthMeters" // Double
        static let maxGrade   = "maxGradePercent" // Double
        static let version    = "version"      // Int64
        static let parent     = "parentRecordName" // String — QUERYABLE
        static let isCurrent  = "isCurrent"    // Int64 (1/0) — QUERYABLE
        static let city       = "city"         // String — QUERYABLE ("seoul")
    }

    enum FF {
        static let segment    = "segmentRecordName" // String — QUERYABLE
        static let kind       = "kind"              // String — QUERYABLE
        static let suggestion = "suggestion"        // String
        static let propPass   = "proposedPassability" // String
        static let propBar    = "proposedBarriers"  // String List
        static let center     = "center"            // Location — QUERYABLE
        static let applied    = "appliedInVersionRecordName" // String
    }

    // MARK: - Identity
    //
    // No sign-up screen, no password, no email. The user's iCloud account is the
    // identity; we only ever see an opaque record ID, never their Apple ID.

    private var cachedUserID: String?

    func currentUserID() async throws -> String {
        if let cachedUserID { return cachedUserID }
        guard let container else { throw CloudError.unavailable }
        let id = try await container.userRecordID()
        cachedUserID = id.recordName
        return id.recordName
    }

    func availability() async -> Availability {
        guard let container else { return .notProvisioned }
        do {
            switch try await container.accountStatus() {
            case .available:            return .available
            case .noAccount, .restricted, .couldNotDetermine, .temporarilyUnavailable:
                                        return .noAccount
            @unknown default:           return .noAccount
            }
        } catch {
            return .unreachable
        }
    }

    // MARK: - Reading

    /// Fetch every current segment within `radius` of a point.
    /// CloudKit evaluates the distance predicate server-side, so a map pan
    /// downloads only what's on screen.
    func fetchSegments(near location: CLLocation,
                       radius: CLLocationDistance = 1_500,
                       limit: Int = 200) async throws -> [RemoteSegment] {
        let db = try database()
        let predicate = NSPredicate(
            format: "\(SF.isCurrent) == 1 AND distanceToLocation:fromLocation:(\(SF.center), %@) < %f",
            location, radius
        )
        let query = CKQuery(recordType: RT.segment, predicate: predicate)
        query.sortDescriptors = [CKLocationSortDescriptor(key: SF.center, relativeLocation: location)]

        let (matches, _) = try await db.records(matching: query, resultsLimit: limit)
        return matches.compactMap { _, result in
            guard case .success(let record) = result else { return nil }
            return RemoteSegment(record: record)
        }
    }

    /// Feedback is fetched by area too, not per-segment, so the map can show
    /// corroboration counts without N round-trips.
    func fetchFeedback(near location: CLLocation,
                       radius: CLLocationDistance = 1_500,
                       limit: Int = 400) async throws -> [RemoteFeedback] {
        let db = try database()
        let predicate = NSPredicate(
            format: "distanceToLocation:fromLocation:(\(FF.center), %@) < %f",
            location, radius
        )
        let query = CKQuery(recordType: RT.feedback, predicate: predicate)
        let (matches, _) = try await db.records(matching: query, resultsLimit: limit)
        return matches.compactMap { _, result in
            guard case .success(let record) = result else { return nil }
            return RemoteFeedback(record: record)
        }
    }

    func fetchBlockages(near location: CLLocation,
                        radius: CLLocationDistance = 1_500,
                        limit: Int = 200) async throws -> [RemoteBlockage] {
        let db = try database()
        let predicate = NSPredicate(
            format: "distanceToLocation:fromLocation:(\(BF.at), %@) < %f", location, radius
        )
        let query = CKQuery(recordType: RT.blockage, predicate: predicate)
        query.sortDescriptors = [CKLocationSortDescriptor(key: BF.at, relativeLocation: location)]
        let (matches, _) = try await db.records(matching: query, resultsLimit: limit)
        return matches.compactMap { _, result in
            guard case .success(let record) = result else { return nil }
            return RemoteBlockage(record: record)
        }
    }

    /// Votes come down by area rather than per blockage, so a map pan costs one
    /// query instead of one per pin.
    func fetchBlockageVotes(near location: CLLocation,
                            radius: CLLocationDistance = 1_500,
                            limit: Int = 400) async throws -> [RemoteBlockageVote] {
        let db = try database()
        let predicate = NSPredicate(
            format: "distanceToLocation:fromLocation:(\(BVF.at), %@) < %f", location, radius
        )
        let query = CKQuery(recordType: RT.blockageVote, predicate: predicate)
        let (matches, _) = try await db.records(matching: query, resultsLimit: limit)
        return matches.compactMap { _, result in
            guard case .success(let record) = result else { return nil }
            return RemoteBlockageVote(record: record)
        }
    }

    /// Full version history for one location — the "누가 어떻게 고쳐왔나" view.
    func fetchVersionChain(rootRecordName: String) async throws -> [RemoteSegment] {
        let db = try database()
        let predicate = NSPredicate(format: "\(SF.parent) == %@", rootRecordName)
        let query = CKQuery(recordType: RT.segment, predicate: predicate)
        let (matches, _) = try await db.records(matching: query, resultsLimit: 50)
        return matches.compactMap { _, result in
            guard case .success(let record) = result else { return nil }
            return RemoteSegment(record: record)
        }.sorted { $0.version < $1.version }
    }

    // MARK: - Writing

    func upload(segment: LocalSegment) async throws -> String {
        let db = try database()
        let id = CKRecord.ID(recordName: segment.recordName)
        let record = CKRecord(recordType: RT.segment, recordID: id)

        record[SF.coords]      = segment.coordsData
        record[SF.center]      = CLLocation(latitude: segment.centerLat, longitude: segment.centerLon)
        record[SF.passability] = segment.passabilityRaw
        record[SF.barriers]    = segment.barrierRaws
        record[SF.note]        = segment.note
        record[SF.length]      = segment.lengthMeters
        record[SF.maxGrade]    = segment.maxGradePercent
        record[SF.version]     = Int64(segment.version)
        record[SF.parent]      = segment.parentRecordName
        record[SF.isCurrent]   = Int64(segment.isCurrent ? 1 : 0)
        record[SF.city]        = "seoul"

        let assets = segment.photoPaths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { CKAsset(fileURL: $0) }
        if !assets.isEmpty { record[SF.photos] = assets }

        let saved = try await db.save(record)
        return saved.recordID.recordName
    }

    /// Publishing an edit is two writes: the new version, and demoting the parent.
    ///
    /// Anyone can edit anyone's segment — that is the point. Nothing is destroyed:
    /// the old version stays queryable, so a bad edit is a revert, not a loss.
    /// CloudKit's default security role lets a user modify only records they
    /// created, which is exactly why demoting the parent uses `.changedKeys` and
    /// is allowed to fail silently.
    func publishEdit(newVersion: LocalSegment, demoting parentRecordName: String) async throws -> String {
        let newName = try await upload(segment: newVersion)

        do {
            let db = try database()
            let parentID = CKRecord.ID(recordName: parentRecordName)
            let parent = try await db.record(for: parentID)
            parent[SF.isCurrent] = Int64(0)
            let op = CKModifyRecordsOperation(recordsToSave: [parent])
            op.savePolicy = .changedKeys
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                op.modifyRecordsResultBlock = { c.resume(with: $0) }
                db.add(op)
            }
        } catch {
            // Not our record to demote. The client resolves this by showing the
            // highest `version` in a chain, so the map stays correct regardless.
        }
        return newName
    }

    func upload(feedback: LocalFeedback) async throws -> String {
        let db = try database()
        let id = CKRecord.ID(recordName: feedback.recordName)
        let record = CKRecord(recordType: RT.feedback, recordID: id)
        record[FF.segment]    = feedback.segmentRecordName
        record[FF.kind]       = feedback.kindRaw
        record[FF.suggestion] = feedback.suggestion
        record[FF.propPass]   = feedback.proposedPassabilityRaw
        record[FF.propBar]    = feedback.proposedBarrierRaws
        record[FF.center]     = CLLocation(latitude: feedback.centerLat, longitude: feedback.centerLon)
        let saved = try await db.save(record)
        return saved.recordID.recordName
    }

    func upload(blockage: LocalBlockage) async throws -> String {
        let db = try database()
        let id = CKRecord.ID(recordName: blockage.recordName)
        let record = CKRecord(recordType: RT.blockage, recordID: id)

        record[BF.at]        = CLLocation(latitude: blockage.lat, longitude: blockage.lon)
        record[BF.placeName] = blockage.placeName
        record[BF.barriers]  = blockage.barrierRaws
        record[BF.stepCount] = blockage.stepCount.map(Int64.init)
        record[BF.note]      = blockage.note
        record[BF.detourMin] = blockage.detourMinutes.map(Int64.init)
        record[BF.detourNote] = blockage.detourNote
        record[BF.city]      = "seoul"
        if let detour = blockage.detourCoordinate {
            record[BF.detour] = CLLocation(latitude: detour.latitude, longitude: detour.longitude)
        }

        let assets = blockage.photoPaths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { CKAsset(fileURL: $0) }
        if !assets.isEmpty { record[BF.photos] = assets }

        let saved = try await db.save(record)
        return saved.recordID.recordName
    }

    func upload(vote: LocalBlockageVote) async throws -> String {
        let db = try database()
        let id = CKRecord.ID(recordName: vote.recordName)
        let record = CKRecord(recordType: RT.blockageVote, recordID: id)
        record[BVF.blockage] = vote.blockageRecordName
        record[BVF.kind]     = vote.kindRaw
        record[BVF.note]     = vote.note
        record[BVF.at]       = CLLocation(latitude: vote.lat, longitude: vote.lon)
        let saved = try await db.save(record)
        return saved.recordID.recordName
    }

    /// Required by App Store guideline 1.2 for any user-generated content.
    func report(targetRecordName: String, reason: String) async throws {
        let db = try database()
        let record = CKRecord(recordType: RT.report)
        record["target"] = targetRecordName
        record["reason"] = reason
        record["reportedAt"] = Date()
        _ = try await db.save(record)
    }

    // MARK: - Error classification

    /// Distinguishes "try again later" from "this will never work", so the outbox
    /// doesn't spin forever on a permanent failure.
    static func isRetryable(_ error: Error) -> Bool {
        // Signing in, or installing a provisioned build, makes this work later —
        // so the record stays in the outbox rather than being marked failed.
        if case CloudError.unavailable = error { return true }
        guard let ck = error as? CKError else { return false }
        switch ck.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable,
             .requestRateLimited, .zoneBusy, .notAuthenticated:
            return true
        default:
            return false
        }
    }
}

// MARK: - Remote value types

struct RemoteSegment: Identifiable, Sendable {
    let id: String
    let coords: [Coord]
    let passability: Passability
    let barriers: [Barrier]
    let note: String
    let lengthMeters: Double
    let maxGradePercent: Double?
    let version: Int
    let parentRecordName: String?
    let isCurrent: Bool
    let authorID: String
    let createdAt: Date
    let photoURLs: [URL]

    init?(record: CKRecord) {
        guard let data = record[CloudKitService.SF.coords] as? Data else { return nil }
        id = record.recordID.recordName
        coords = .decode(data)
        passability = Passability(rawValue: record[CloudKitService.SF.passability] as? String ?? "") ?? .caution
        barriers = (record[CloudKitService.SF.barriers] as? [String] ?? []).compactMap(Barrier.init(rawValue:))
        note = record[CloudKitService.SF.note] as? String ?? ""
        lengthMeters = record[CloudKitService.SF.length] as? Double ?? 0
        maxGradePercent = record[CloudKitService.SF.maxGrade] as? Double
        version = Int(record[CloudKitService.SF.version] as? Int64 ?? 1)
        parentRecordName = record[CloudKitService.SF.parent] as? String
        isCurrent = (record[CloudKitService.SF.isCurrent] as? Int64 ?? 1) == 1
        authorID = record.creatorUserRecordID?.recordName ?? ""
        createdAt = record.creationDate ?? .now
        photoURLs = (record[CloudKitService.SF.photos] as? [CKAsset] ?? []).compactMap(\.fileURL)
    }
}

struct RemoteBlockage: Identifiable, Sendable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let placeName: String
    let barriers: [Barrier]
    let stepCount: Int?
    let note: String
    let detour: CLLocationCoordinate2D?
    let detourMinutes: Int?
    let detourNote: String
    let authorID: String
    let createdAt: Date
    let photoURLs: [URL]

    init?(record: CKRecord) {
        guard let at = record[CloudKitService.BF.at] as? CLLocation else { return nil }
        id = record.recordID.recordName
        coordinate = at.coordinate
        placeName = record[CloudKitService.BF.placeName] as? String ?? ""
        barriers = (record[CloudKitService.BF.barriers] as? [String] ?? []).compactMap(Barrier.init(rawValue:))
        stepCount = (record[CloudKitService.BF.stepCount] as? Int64).map(Int.init)
        note = record[CloudKitService.BF.note] as? String ?? ""
        detour = (record[CloudKitService.BF.detour] as? CLLocation)?.coordinate
        detourMinutes = (record[CloudKitService.BF.detourMin] as? Int64).map(Int.init)
        detourNote = record[CloudKitService.BF.detourNote] as? String ?? ""
        authorID = record.creatorUserRecordID?.recordName ?? ""
        createdAt = record.creationDate ?? .now
        photoURLs = (record[CloudKitService.BF.photos] as? [CKAsset] ?? []).compactMap(\.fileURL)
    }
}

struct RemoteBlockageVote: Identifiable, Sendable {
    let id: String
    let blockageRecordName: String
    let kind: BlockageVoteKind
    let note: String
    let authorID: String
    let createdAt: Date

    init?(record: CKRecord) {
        guard let target = record[CloudKitService.BVF.blockage] as? String,
              let kindRaw = record[CloudKitService.BVF.kind] as? String,
              let kind = BlockageVoteKind(rawValue: kindRaw) else { return nil }
        id = record.recordID.recordName
        blockageRecordName = target
        self.kind = kind
        note = record[CloudKitService.BVF.note] as? String ?? ""
        authorID = record.creatorUserRecordID?.recordName ?? ""
        createdAt = record.creationDate ?? .now
    }
}

struct RemoteFeedback: Identifiable, Sendable {
    let id: String
    let segmentRecordName: String
    let kind: FeedbackKind
    let suggestion: String
    let proposedPassability: Passability?
    let proposedBarriers: [Barrier]
    let authorID: String
    let createdAt: Date

    init?(record: CKRecord) {
        guard let seg = record[CloudKitService.FF.segment] as? String,
              let kindRaw = record[CloudKitService.FF.kind] as? String,
              let kind = FeedbackKind(rawValue: kindRaw) else { return nil }
        id = record.recordID.recordName
        segmentRecordName = seg
        self.kind = kind
        suggestion = record[CloudKitService.FF.suggestion] as? String ?? ""
        proposedPassability = (record[CloudKitService.FF.propPass] as? String).flatMap(Passability.init(rawValue:))
        proposedBarriers = (record[CloudKitService.FF.propBar] as? [String] ?? []).compactMap(Barrier.init(rawValue:))
        authorID = record.creatorUserRecordID?.recordName ?? ""
        createdAt = record.creationDate ?? .now
    }
}
