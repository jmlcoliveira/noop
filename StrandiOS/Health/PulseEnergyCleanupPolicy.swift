import Foundation

/// One active-energy sample considered by Pulse's reviewed duplicate cleanup.
struct PulseEnergyCleanupRecord: Codable, Equatable, Sendable {
    let uuid: String
    let sourceBundle: String
    let startUnix: Double
    let endUnix: Double
    let kcal: Double
    let externalUUID: String?
    let syncIdentifier: String?
}

/// An exact, reviewable cleanup plan. `retained` includes every input record not selected for removal,
/// including foreign, invalid, tagged, protected, and singleton records.
struct PulseEnergyCleanupPlan: Codable, Equatable, Sendable {
    let remove: [String]
    let retained: [String]
    /// Number of eligible exact-value groups with at least two Pulse-authored samples.
    let duplicateGroupCount: Int
}

/// Conservative duplicate selection for the explicit Pulse active-energy repair.
///
/// The native wrapper is responsible for prefiltering approved dates and passing only the HealthKit
/// records it can identify. This pure helper never approximates timestamps or quantities and never
/// treats a missing read as permission to delete.
enum PulseEnergyCleanupPolicy {
    private struct ExactSampleKey: Hashable {
        let startUnixBits: UInt64
        let endUnixBits: UInt64
        let kcalBits: UInt64
    }

    static func plan(records: [PulseEnergyCleanupRecord], protectedUUIDs: Set<String>,
                     sourceBundle: String) -> PulseEnergyCleanupPlan? {
        var seen = Set<String>()
        for record in records {
            guard !record.uuid.isEmpty, seen.insert(record.uuid).inserted else { return nil }
        }

        var groups: [ExactSampleKey: [PulseEnergyCleanupRecord]] = [:]
        for record in records where isEligible(record, sourceBundle: sourceBundle) {
            let key = ExactSampleKey(startUnixBits: record.startUnix.bitPattern,
                                     endUnixBits: record.endUnix.bitPattern,
                                     kcalBits: record.kcal.bitPattern)
            groups[key, default: []].append(record)
        }

        var remove = Set<String>()
        var duplicateGroupCount = 0
        for group in groups.values where group.count > 1 {
            duplicateGroupCount += 1
            let protected = group.filter { protectedUUIDs.contains($0.uuid) }
            let tagged = group.filter { $0.externalUUID != nil || $0.syncIdentifier != nil }
            let keep = Set((protected + tagged).map(\.uuid))
            if keep.isEmpty {
                // No current-workout association or stable metadata identifies a preferred sample.
                // Keep one deterministic representative and remove only the excess identical copies.
                let survivor = group.map(\.uuid).min()!
                for record in group where record.uuid != survivor { remove.insert(record.uuid) }
            } else {
                for record in group where !keep.contains(record.uuid) { remove.insert(record.uuid) }
            }
        }

        return PulseEnergyCleanupPlan(remove: remove.sorted(),
                                      retained: seen.subtracting(remove).sorted(),
                                      duplicateGroupCount: duplicateGroupCount)
    }

    private static func isEligible(_ record: PulseEnergyCleanupRecord, sourceBundle: String) -> Bool {
        record.sourceBundle == sourceBundle
            && record.startUnix.isFinite
            && record.endUnix.isFinite
            && record.endUnix > record.startUnix
            && record.kcal.isFinite
            && record.kcal > 0
    }
}
