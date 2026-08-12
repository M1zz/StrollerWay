import SwiftUI
import SwiftData
import TipKit

@main
@MainActor
struct StrollerWayApp: App {

    /// Local-only container. Do NOT attach a CloudKit container here — SwiftData's
    /// automatic sync targets the *private* database, and everything in this app is
    /// deliberately public and shared. The public-database traffic is hand-rolled
    /// in CloudKitService.
    static let container: ModelContainer = {
        let schema = Schema([LocalSegment.self, LocalFeedback.self, BlockedAuthor.self,
                             LocalBlockage.self, LocalBlockageVote.self])
        do {
            return try ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)]
            )
        } catch {
            // An unreadable store (failed migration, full disk) must not stop
            // someone from recording the walk they're already on. Memory-only
            // keeps the app usable for this session instead of crashing at launch.
            return try! ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
            )
        }
    }()

    @State private var sync = SyncCoordinator(context: ModelContext(StrollerWayApp.container))

    init() {
        // Tips stay hidden until this runs. Throws only if called twice, and a
        // missing tip is never worth taking the app down over.
        try? Tips.configure()
    }

    var body: some Scene {
        WindowGroup {
            MapScreen()
                .environment(sync)
        }
        .modelContainer(Self.container)
    }
}
