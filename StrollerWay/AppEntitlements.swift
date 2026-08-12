import Foundation

/// Reads the entitlements this process was actually signed with.
///
/// Needed because `CKContainer(identifier:)` **traps** — not throws, not raises —
/// when the process has no `com.apple.developer.icloud-container-identifiers`
/// entitlement for that container. There is nothing to catch, so the only way to
/// stay alive is to ask before touching CloudKit at all. That happens on every
/// simulator build signed without a development team, which is where most people
/// first run this app.
///
/// iOS has no public `SecTask` API, so the answer comes from the code signature
/// embedded in our own executable: a `CSMAGIC_EMBEDDED_ENTITLEMENTS` blob
/// (`0xfade7171`) holding a plist. A fat binary carries one blob per slice, so
/// every match is parsed and unioned.
enum AppEntitlements {

    /// iCloud containers this build may open. Empty means "not provisioned for
    /// CloudKit" — the app then runs local-only rather than crashing.
    static let iCloudContainers: Set<String> = {
        let key = "com.apple.developer.icloud-container-identifiers"
        return Set(plists.flatMap { $0[key] as? [String] ?? [] })
    }()

    private static let magic = Data([0xfa, 0xde, 0x71, 0x71])

    private static var plists: [[String: Any]] {
        guard let url = Bundle.main.executableURL,
              let binary = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return [] }

        var results: [[String: Any]] = []
        var searchFrom = binary.startIndex

        while let found = binary.range(of: magic, in: searchFrom..<binary.endIndex) {
            searchFrom = found.upperBound

            // Blob header: 4-byte magic, 4-byte big-endian total length.
            let lengthEnd = found.upperBound + 4
            guard lengthEnd <= binary.endIndex else { break }
            let length = binary[found.upperBound..<lengthEnd]
                .reduce(into: UInt32(0)) { $0 = $0 << 8 | UInt32($1) }

            // A stray 0xfade7171 in ordinary data won't have a plausible length.
            let bodyEnd = found.lowerBound + Int(length)
            guard length > 8, bodyEnd <= binary.endIndex else { continue }

            if let plist = try? PropertyListSerialization.propertyList(
                from: binary[lengthEnd..<bodyEnd], format: nil
            ) as? [String: Any] {
                results.append(plist)
            }
        }
        return results
    }
}
