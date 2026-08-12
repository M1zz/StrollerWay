import Foundation
import CoreLocation
import SwiftData
import Observation

/// Offline-first bridge between the local SwiftData store and CloudKit.
///
/// Recording happens in stairwells, underpasses and alleys where there is no
/// signal, so nothing in the capture path is allowed to depend on the network.
/// Writes land in the local store immediately with `syncState == .pending`, and
/// this drains the outbox whenever it can.
@Observable
@MainActor
final class SyncCoordinator {

    private let context: ModelContext
    private let service = CloudKitService.shared

    private(set) var isSyncing = false
    private(set) var lastError: String?
    private(set) var pendingCount = 0

    /// Resolved on the first sync attempt. Anything but `.available` puts the app
    /// in local-only mode: everything still records, nothing leaves the device.
    private(set) var cloudStatus: CloudKitService.Availability?

    private var downloadedTiles: Set<String> = []
    private var myUserID: String?

    init(context: ModelContext) {
        self.context = context
    }


    // MARK: - Creating

    func createSegment(coords: [Coord],
                       passability: Passability,
                       barriers: [Barrier],
                       note: String,
                       photoPaths: [String],
                       maxGrade: Double?) -> LocalSegment {
        let segment = LocalSegment(
            coords: coords,
            passability: passability,
            barriers: barriers,
            note: note,
            photoPaths: photoPaths,
            lengthMeters: GeoUtils.length(of: coords),
            maxGradePercent: maxGrade,
            authorID: myUserID ?? "",
            isMine: true
        )
        context.insert(segment)
        try? context.save()
        Task { await drainOutbox() }
        return segment
    }

    /// A spot you can't get through, plus the way around it.
    ///
    /// Unlike a segment this needs no walking and no GPS trace — someone is
    /// standing in front of the steps with one hand on a pram. Everything after
    /// the location is optional so the report can be finished in half a minute.
    @discardableResult
    func createBlockage(at coordinate: CLLocationCoordinate2D,
                        placeName: String,
                        barriers: [Barrier],
                        stepCount: Int?,
                        note: String,
                        photoPaths: [String] = [],
                        detour: CLLocationCoordinate2D?,
                        detourMinutes: Int?,
                        detourNote: String) -> LocalBlockage {
        let blockage = LocalBlockage(
            coordinate: coordinate,
            placeName: placeName,
            barriers: barriers,
            stepCount: stepCount,
            note: note,
            photoPaths: photoPaths,
            detour: detour,
            detourMinutes: detourMinutes,
            detourNote: detourNote,
            authorID: myUserID ?? "",
            isMine: true
        )
        context.insert(blockage)
        try? context.save()
        Task { await drainOutbox() }
        return blockage
    }

    /// "Still there" / "you can get through now", from someone who just walked it.
    ///
    /// The counts on the blockage are bumped locally so the map reacts at once;
    /// they're recomputed from the votes on the next download, which is what makes
    /// them right across devices.
    func vote(on blockage: LocalBlockage, kind: BlockageVoteKind, note: String = "") {
        let vote = LocalBlockageVote(
            blockageRecordName: blockage.recordName,
            kind: kind,
            note: note,
            coordinate: blockage.coordinate,
            authorID: myUserID ?? "",
            isMine: true
        )
        context.insert(vote)
        switch kind {
        case .stillThere: blockage.stillThereCount += 1
        case .resolved:   blockage.resolvedCount += 1
        }
        try? context.save()
        Task { await drainOutbox() }
    }

    /// An edit is a new version, never an overwrite. This is what makes open
    /// editing survivable: vandalism is one tap to revert, and the map keeps a
    /// record of who changed what and why.
    @discardableResult
    func publishEdit(on original: LocalSegment,
                     coords: [Coord]? = nil,
                     passability: Passability,
                     barriers: [Barrier],
                     note: String,
                     resolving feedback: LocalFeedback? = nil) -> LocalSegment {
        let rootName = original.parentRecordName ?? original.recordName
        let newVersion = LocalSegment(
            coords: coords ?? original.coords,
            passability: passability,
            barriers: barriers,
            note: note,
            photoPaths: original.photoPaths,
            lengthMeters: original.lengthMeters,
            maxGradePercent: original.maxGradePercent,
            version: original.version + 1,
            parentRecordName: rootName,
            isCurrent: true,
            authorID: myUserID ?? "",
            isMine: true
        )
        original.isCurrent = false
        context.insert(newVersion)

        if let feedback {
            feedback.appliedInVersionRecordName = newVersion.recordName
        }
        try? context.save()

        Task {
            guard await cloudIsUsable() else { refreshPendingCount(); return }
            do {
                _ = try await service.publishEdit(newVersion: newVersion,
                                                  demoting: original.recordName)
                newVersion.syncStateRaw = SyncState.synced.rawValue
                try? context.save()
            } catch {
                handle(error)
            }
        }
        return newVersion
    }

    func addFeedback(to segment: LocalSegment,
                     kind: FeedbackKind,
                     suggestion: String = "",
                     proposedPassability: Passability? = nil,
                     proposedBarriers: [Barrier] = []) {
        let feedback = LocalFeedback(
            segmentRecordName: segment.recordName,
            kind: kind,
            suggestion: suggestion,
            proposedPassability: proposedPassability,
            proposedBarriers: proposedBarriers,
            center: CLLocationCoordinate2D(latitude: segment.centerLat, longitude: segment.centerLon),
            authorID: myUserID ?? "",
            isMine: true
        )
        context.insert(feedback)
        switch kind {
        case .helpful:   segment.helpfulCount += 1
        case .needsWork: segment.needsWorkCount += 1
        }
        try? context.save()
        Task { await drainOutbox() }
    }

    // MARK: - Outbox

    func drainOutbox() async {
        guard !isSyncing else { return }
        guard await cloudIsUsable() else {
            // Not an error: the local store already has everything. The banner
            // explains the mode, and the outbox drains itself once iCloud returns.
            refreshPendingCount()
            return
        }
        isSyncing = true
        defer { isSyncing = false; refreshPendingCount() }

        myUserID = try? await service.currentUserID()

        let pending = SyncState.pending.rawValue
        let segments = (try? context.fetch(
            FetchDescriptor<LocalSegment>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? []

        for segment in segments {
            do {
                _ = try await service.upload(segment: segment)
                segment.syncStateRaw = SyncState.synced.rawValue
            } catch {
                segment.syncStateRaw = CloudKitService.isRetryable(error)
                    ? SyncState.pending.rawValue
                    : SyncState.failed.rawValue
                handle(error)
            }
        }

        let feedbacks = (try? context.fetch(
            FetchDescriptor<LocalFeedback>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? []

        for feedback in feedbacks {
            do {
                _ = try await service.upload(feedback: feedback)
                feedback.syncStateRaw = SyncState.synced.rawValue
            } catch {
                feedback.syncStateRaw = CloudKitService.isRetryable(error)
                    ? SyncState.pending.rawValue
                    : SyncState.failed.rawValue
                handle(error)
            }
        }

        let blockages = (try? context.fetch(
            FetchDescriptor<LocalBlockage>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? []

        for blockage in blockages {
            do {
                _ = try await service.upload(blockage: blockage)
                blockage.syncStateRaw = SyncState.synced.rawValue
            } catch {
                blockage.syncStateRaw = CloudKitService.isRetryable(error)
                    ? SyncState.pending.rawValue
                    : SyncState.failed.rawValue
                handle(error)
            }
        }

        let votes = (try? context.fetch(
            FetchDescriptor<LocalBlockageVote>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? []

        for vote in votes {
            do {
                _ = try await service.upload(vote: vote)
                vote.syncStateRaw = SyncState.synced.rawValue
            } catch {
                vote.syncStateRaw = CloudKitService.isRetryable(error)
                    ? SyncState.pending.rawValue
                    : SyncState.failed.rawValue
                handle(error)
            }
        }
        try? context.save()
    }

    // MARK: - Downloading

    /// Called when the map settles on a new region.
    func loadArea(around coordinate: CLLocationCoordinate2D,
                  radius: CLLocationDistance = 1_500,
                  force: Bool = false) async {
        let tile = GeoUtils.tileKey(coordinate)
        if !force && downloadedTiles.contains(tile) { return }
        guard await cloudIsUsable() else { return }

        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        do {
            async let remoteSegments = service.fetchSegments(near: location, radius: radius)
            async let remoteFeedback = service.fetchFeedback(near: location, radius: radius)
            async let remoteBlockages = service.fetchBlockages(near: location, radius: radius)
            async let remoteVotes = service.fetchBlockageVotes(near: location, radius: radius)
            let (segments, feedback, blockages, votes) =
                try await (remoteSegments, remoteFeedback, remoteBlockages, remoteVotes)

            let blocked = Set(((try? context.fetch(FetchDescriptor<BlockedAuthor>())) ?? [])
                .map(\.authorID))

            var counts: [String: (helpful: Int, needsWork: Int)] = [:]
            for item in feedback where !blocked.contains(item.authorID) {
                var entry = counts[item.segmentRecordName] ?? (0, 0)
                if item.kind == .helpful { entry.helpful += 1 } else { entry.needsWork += 1 }
                counts[item.segmentRecordName] = entry
            }

            var tallies: [String: (still: Int, resolved: Int)] = [:]
            for vote in votes where !blocked.contains(vote.authorID) {
                var entry = tallies[vote.blockageRecordName] ?? (0, 0)
                if vote.kind == .stillThere { entry.still += 1 } else { entry.resolved += 1 }
                tallies[vote.blockageRecordName] = entry
            }

            for remote in segments where !blocked.contains(remote.authorID) {
                upsert(remote, counts: counts[remote.id] ?? (0, 0))
            }
            for remote in feedback where !blocked.contains(remote.authorID) {
                upsert(remote)
            }
            for remote in blockages where !blocked.contains(remote.authorID) {
                upsert(remote, tally: tallies[remote.id] ?? (0, 0))
            }
            try? context.save()
            downloadedTiles.insert(tile)
            lastError = nil
        } catch {
            handle(error)
        }
    }

    private func upsert(_ remote: RemoteSegment, counts: (helpful: Int, needsWork: Int)) {
        let name = remote.id
        let existing = try? context.fetch(
            FetchDescriptor<LocalSegment>(predicate: #Predicate { $0.recordName == name })
        ).first

        if let existing {
            existing.isCurrent = remote.isCurrent
            existing.helpfulCount = max(existing.helpfulCount, counts.helpful)
            existing.needsWorkCount = max(existing.needsWorkCount, counts.needsWork)
            existing.syncStateRaw = SyncState.synced.rawValue
            return
        }

        let local = LocalSegment(
            recordName: remote.id,
            coords: remote.coords,
            passability: remote.passability,
            barriers: remote.barriers,
            note: remote.note,
            lengthMeters: remote.lengthMeters,
            maxGradePercent: remote.maxGradePercent,
            version: remote.version,
            parentRecordName: remote.parentRecordName,
            isCurrent: remote.isCurrent,
            authorID: remote.authorID,
            isMine: remote.authorID == myUserID,
            createdAt: remote.createdAt,
            syncState: .synced,
            helpfulCount: counts.helpful,
            needsWorkCount: counts.needsWork
        )
        context.insert(local)
    }

    private func upsert(_ remote: RemoteBlockage, tally: (still: Int, resolved: Int)) {
        let name = remote.id
        let existing = try? context.fetch(
            FetchDescriptor<LocalBlockage>(predicate: #Predicate { $0.recordName == name })
        ).first

        if let existing {
            // Server tallies win outright rather than max()-ing: a vote can be
            // withdrawn upstream, and a local count that only ever grows would
            // keep a resolved blockage looking live forever.
            existing.stillThereCount = tally.still
            existing.resolvedCount = tally.resolved
            existing.syncStateRaw = SyncState.synced.rawValue
            return
        }

        // CKAsset file URLs point at temporaries that vanish once the fetch's
        // records go out of scope, so a downloaded photo has to be copied out
        // now or not at all.
        let adopted = remote.photoURLs.compactMap(PhotoStore.adopt)

        context.insert(LocalBlockage(
            recordName: remote.id,
            coordinate: remote.coordinate,
            placeName: remote.placeName,
            barriers: remote.barriers,
            stepCount: remote.stepCount,
            note: remote.note,
            photoPaths: adopted,
            detour: remote.detour,
            detourMinutes: remote.detourMinutes,
            detourNote: remote.detourNote,
            authorID: remote.authorID,
            isMine: remote.authorID == myUserID,
            createdAt: remote.createdAt,
            syncState: .synced,
            stillThereCount: tally.still,
            resolvedCount: tally.resolved
        ))
    }

    private func upsert(_ remote: RemoteFeedback) {
        let name = remote.id
        let exists = ((try? context.fetch(
            FetchDescriptor<LocalFeedback>(predicate: #Predicate { $0.recordName == name })
        )) ?? []).isEmpty == false
        guard !exists else { return }

        let local = LocalFeedback(
            recordName: remote.id,
            segmentRecordName: remote.segmentRecordName,
            kind: remote.kind,
            suggestion: remote.suggestion,
            proposedPassability: remote.proposedPassability,
            proposedBarriers: remote.proposedBarriers,
            center: .init(latitude: 0, longitude: 0),
            authorID: remote.authorID,
            isMine: remote.authorID == myUserID,
            createdAt: remote.createdAt,
            syncState: .synced
        )
        context.insert(local)
    }

    // MARK: - Moderation (App Store guideline 1.2)

    func block(authorID: String) {
        guard !authorID.isEmpty else { return }
        context.insert(BlockedAuthor(authorID: authorID))
        let toHide = (try? context.fetch(
            FetchDescriptor<LocalSegment>(predicate: #Predicate { $0.authorID == authorID })
        )) ?? []
        toHide.forEach { context.delete($0) }
        let blockagesToHide = (try? context.fetch(
            FetchDescriptor<LocalBlockage>(predicate: #Predicate { $0.authorID == authorID })
        )) ?? []
        blockagesToHide.forEach { context.delete($0) }
        try? context.save()
    }

    func report(recordName: String, reason: String) {
        Task {
            guard await cloudIsUsable() else { return }
            try? await service.report(targetRecordName: recordName, reason: reason)
        }
    }

    // MARK: - Helpers

    /// Single gate in front of every network call. Nothing in this class may talk
    /// to CloudKit without passing through here first.
    private func cloudIsUsable() async -> Bool {
        let status = await service.availability()
        cloudStatus = status
        if status != .available { lastError = nil }
        return status == .available
    }

    private func refreshPendingCount() {
        let pending = SyncState.pending.rawValue
        let segs = (try? context.fetchCount(
            FetchDescriptor<LocalSegment>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? 0
        let fbs = (try? context.fetchCount(
            FetchDescriptor<LocalFeedback>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? 0
        let blk = (try? context.fetchCount(
            FetchDescriptor<LocalBlockage>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? 0
        let vts = (try? context.fetchCount(
            FetchDescriptor<LocalBlockageVote>(predicate: #Predicate { $0.syncStateRaw == pending })
        )) ?? 0
        pendingCount = segs + fbs + blk + vts
    }

    private func handle(_ error: Error) {
        lastError = CloudKitService.isRetryable(error)
            ? "지금은 연결이 어려워요. 기록은 기기에 저장해뒀다가 자동으로 올릴게요."
            : "저장하지 못했어요: \(error.localizedDescription)"
    }
}
