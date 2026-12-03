#if DEBUG && os(iOS)
import CryptoKit
import Foundation
import HealthKit

/// Explicitly launched repair for the duplicate Pulse energy samples diagnosed on these three days.
/// Ordinary app launches never enter this path. Preview and apply both suspend normal Health sync.
@MainActor
enum PulseEnergyCleanup {
    nonisolated private static let flag = "--pulse-energy-cleanup"
    nonisolated private static let requestFileName = "pulse-energy-cleanup-request.json"
    private static let approvedDays = ["2026-11-06", "2026-11-12", "2026-11-15"]
    private static let sourceBundle = "dev.pulse.companion.noop"
    private static let sampleLimit = 50_000
    private static let previewName = "pulse-energy-cleanup-preview.json"
    private static let resultName = "pulse-energy-cleanup-result.json"
    private static var running = false
    private static var operationMode = "idle"
    private static var removedSoFar = 0

    nonisolated static var requested: Bool {
        ProcessInfo.processInfo.arguments.contains(flag) || fileRequestArguments() != nil
    }

    private struct Request: Decodable, Sendable {
        let arguments: [String]
        let expiresUnix: Double
    }

    /// A Bluetooth restoration can launch the process before Xcode supplies its launch arguments.
    /// A short-lived, app-container request keeps the same explicit command available in that case.
    nonisolated private static func fileRequestArguments() -> [String]? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let data = try? Data(contentsOf: caches.appendingPathComponent(requestFileName)),
              let request = try? JSONDecoder().decode(Request.self, from: data) else { return nil }
        let remaining = request.expiresUnix - Date().timeIntervalSince1970
        guard remaining > 0, remaining <= 3_600 else { return nil }
        let args = request.arguments
        guard args == ["preview"] || args == ["verify"]
            || (args.count == 2 && args[0] == "apply"
                && args[1].range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil)
        else { return nil }
        return args
    }

    private struct Snapshot {
        let samples: [HKQuantitySample]
        let records: [PulseEnergyCleanupRecord]
        let protectedUUIDs: Set<String>
    }

    private struct Preview: Codable {
        let schemaVersion: Int
        let token: String
        let createdUnix: Double
        let days: [String]
        let sourceBundle: String
        let records: [PulseEnergyCleanupRecord]
        let protectedUUIDs: [String]
        let plan: PulseEnergyCleanupPlan
        let backupArchiveSHA256: String
    }

    private struct Result: Codable {
        let mode: String
        let removedUUIDs: [String]
        let alreadyAbsentCount: Int
        let remainingRemovableCount: Int?
        let protectedRecordsPreserved: Bool?
        let foreignRecordsPreserved: Bool?
        let countsByDayAndSource: [String: Int]
        let dailyActiveKcal: [String: Double]
        let error: String?
    }

    private struct Progress: Codable {
        let mode: String
        let phase: String
        let removedCount: Int
        let updatedUnix: Double
    }

    private struct CurrentRecords: Codable {
        let days: [String]
        let records: [PulseEnergyCleanupRecord]
        let protectedUUIDs: [String]
    }

    private enum RepairError: Error {
        case invalidArguments, invalidScope, queryFailed, truncated, ambiguousRecords
        case stalePreview, previewChanged, backupFailed, authorizationMissing, recordsChanged
    }

    static func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        var removed: [String] = []
        var alreadyAbsent = 0
        var mode = "invalid"
        do {
            guard Bundle.main.bundleIdentifier == sourceBundle else {
                throw RepairError.invalidScope
            }
            let args: [String]
            if let request = fileRequestArguments() {
                args = request
            } else if let index = ProcessInfo.processInfo.arguments.firstIndex(of: flag) {
                args = Array(ProcessInfo.processInfo.arguments.dropFirst(index + 1))
            } else {
                throw RepairError.invalidArguments
            }
            guard let first = args.first else { throw RepairError.invalidArguments }
            mode = first
            try progress(mode, phase: "started", removedCount: 0)
            let health = HKHealthStore()
            if args == ["preview"] {
                let snapshot = try await snapshot(health)
                guard let plan = PulseEnergyCleanupPolicy.plan(records: snapshot.records,
                        protectedUUIDs: snapshot.protectedUUIDs, sourceBundle: sourceBundle) else {
                    throw RepairError.ambiguousRecords
                }
                let token = UUID().uuidString
                let selectedIDs = Set(plan.remove)
                let selected = snapshot.samples.filter { selectedIDs.contains($0.uuid.uuidString) }
                let archive = try NSKeyedArchiver.archivedData(withRootObject: selected,
                                                              requiringSecureCoding: true)
                let archiveURL = try backupFile(token: token, extension: "archive")
                try archive.write(to: archiveURL, options: .withoutOverwriting)
                guard try Data(contentsOf: archiveURL) == archive else { throw RepairError.backupFailed }
                let preview = Preview(schemaVersion: 1, token: token,
                    createdUnix: Date().timeIntervalSince1970, days: approvedDays,
                    sourceBundle: sourceBundle, records: snapshot.records,
                    protectedUUIDs: snapshot.protectedUUIDs.sorted(), plan: plan,
                    backupArchiveSHA256: sha256(archive))
                try persist(preview, name: previewName)
                let previewData = try Data(contentsOf: file(previewName))
                let backupJSON = try backupFile(token: token, extension: "json")
                try previewData.write(to: backupJSON, options: .withoutOverwriting)
                guard try Data(contentsOf: backupJSON) == previewData else { throw RepairError.backupFailed }
                try await persistResult(mode: mode, removed: [], alreadyAbsent: 0,
                                        before: snapshot, after: snapshot, health: health)
            } else if args == ["verify"] {
                let current = try await snapshot(health)
                try await persistResult(mode: mode, removed: [], alreadyAbsent: 0,
                                        before: current, after: current, health: health)
            } else if args.count == 2, args[0] == "apply" {
                let data = try Data(contentsOf: file(previewName))
                let digest = sha256(data)
                guard args[1] == digest else { throw RepairError.previewChanged }
                let preview = try JSONDecoder().decode(Preview.self, from: data)
                guard preview.schemaVersion == 1, preview.days == approvedDays,
                      preview.sourceBundle == sourceBundle else { throw RepairError.invalidScope }
                let age = Date().timeIntervalSince1970 - preview.createdUnix
                guard age >= 0, age < 1_800 else { throw RepairError.stalePreview }
                let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!
                guard health.authorizationStatus(for: energy) == .sharingAuthorized else {
                    throw RepairError.authorizationMissing
                }

                let before = try await snapshot(health)
                try progress(mode, phase: "snapshot ready", removedCount: 0)
                guard let currentPlan = PulseEnergyCleanupPolicy.plan(records: before.records,
                        protectedUUIDs: before.protectedUUIDs, sourceBundle: sourceBundle) else {
                    throw RepairError.ambiguousRecords
                }
                let intended = Set(preview.plan.remove)
                guard intended.count == preview.plan.remove.count, intended.count <= 10_000 else {
                    throw RepairError.invalidScope
                }
                let currentRecords = Dictionary(uniqueKeysWithValues: before.records.map { ($0.uuid, $0) })
                let previewRecords = Dictionary(uniqueKeysWithValues: preview.records.map { ($0.uuid, $0) })
                // An empty, permission-hidden read must never be mistaken for an already-applied plan.
                guard Set(preview.plan.retained).isSubset(of: Set(currentRecords.keys)) else {
                    throw RepairError.recordsChanged
                }
                let present = intended.intersection(Set(currentRecords.keys))
                guard present.isSubset(of: Set(currentPlan.remove)), present.allSatisfy({
                    currentRecords[$0] == previewRecords[$0]
                }) else { throw RepairError.recordsChanged }
                alreadyAbsent = intended.count - present.count
                let selected = before.samples.filter { present.contains($0.uuid.uuidString) }
                guard selected.count == present.count, selected.allSatisfy({
                    $0.sourceRevision.source.bundleIdentifier == sourceBundle
                        && !before.protectedUUIDs.contains($0.uuid.uuidString)
                        && $0.metadata?[HKMetadataKeyExternalUUID] == nil
                        && $0.metadata?[HKMetadataKeySyncIdentifier] == nil
                }) else { throw RepairError.invalidScope }

                // Preview created immutable backups before review. Retries never overwrite them.
                let backupJSON = try Data(contentsOf: backupFile(token: preview.token, extension: "json"))
                let archive = try Data(contentsOf: backupFile(token: preview.token, extension: "archive"))
                guard backupJSON == data, sha256(archive) == preview.backupArchiveSHA256 else {
                    throw RepairError.backupFailed
                }
                try progress(mode, phase: "backup verified", removedCount: 0)

                var offset = 0
                while offset < selected.count {
                    let batch = Array(selected[offset..<min(offset + 500, selected.count)])
                    try progress(mode, phase: "deleting batch", removedCount: removed.count)
                    try await health.delete(batch)
                    removed += batch.map { $0.uuid.uuidString }
                    offset += batch.count
                    try progress(mode, phase: "batch deleted", removedCount: removed.count)
                }
                try progress(mode, phase: "verifying records", removedCount: removed.count)
                let after = try await snapshot(health)
                guard removed.allSatisfy({ id in !after.records.contains { $0.uuid == id } }) else {
                    throw RepairError.recordsChanged
                }
                try await persistResult(mode: mode, removed: removed, alreadyAbsent: alreadyAbsent,
                                        before: before, after: after, health: health)
            } else {
                throw RepairError.invalidArguments
            }
            try progress(mode, phase: "completed", removedCount: removed.count)
            NSLog("[PulseEnergyCleanup] finished mode=%@ removed=%d", mode, removed.count)
        } catch {
            let result = Result(mode: mode, removedUUIDs: removed, alreadyAbsentCount: alreadyAbsent,
                remainingRemovableCount: nil, protectedRecordsPreserved: nil,
                foreignRecordsPreserved: nil, countsByDayAndSource: [:], dailyActiveKcal: [:],
                error: String(describing: error))
            try? persist(result, name: resultName)
            try? progress(mode, phase: "failed", removedCount: removed.count)
            NSLog("[PulseEnergyCleanup] failed mode=%@ removed=%d", mode, removed.count)
        }
    }

    private static func intervals() throws -> [(Date, Date)] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return try approvedDays.map { text in
            guard let start = formatter.date(from: text), formatter.string(from: start) == text,
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else {
                throw RepairError.invalidScope
            }
            return (start, end)
        }
    }

    private static func query(_ health: HKHealthStore, type: HKSampleType,
                              predicate: NSPredicate, limit: Int) async throws -> [HKSample] {
        try progress(operationMode, phase: "query \(type.identifier)", removedCount: removedSoFar)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: limit,
                                      sortDescriptors: nil) { _, samples, error in
                guard error == nil, let samples else {
                    continuation.resume(throwing: RepairError.queryFailed); return
                }
                guard samples.count < limit else {
                    continuation.resume(throwing: RepairError.truncated); return
                }
                continuation.resume(returning: samples)
            }
            health.execute(query)
        }
    }

    private static func snapshot(_ health: HKHealthStore) async throws -> Snapshot {
        let windows = try intervals()
        let dates = NSCompoundPredicate(orPredicateWithSubpredicates: windows.map {
            HKQuery.predicateForSamples(withStart: $0.0, end: $0.1, options: [.strictStartDate])
        })
        let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!
        let samples = try await query(health, type: energy, predicate: dates, limit: sampleLimit)
            .compactMap { $0 as? HKQuantitySample }
            .filter { sample in windows.contains { sample.startDate >= $0.0 && sample.startDate < $0.1 } }
        let records = samples.map { sample in
            PulseEnergyCleanupRecord(uuid: sample.uuid.uuidString,
                sourceBundle: sample.sourceRevision.source.bundleIdentifier,
                startUnix: sample.startDate.timeIntervalSince1970,
                endUnix: sample.endDate.timeIntervalSince1970,
                kcal: sample.quantity.doubleValue(for: .kilocalorie()),
                externalUUID: sample.metadata?[HKMetadataKeyExternalUUID] as? String,
                syncIdentifier: sample.metadata?[HKMetadataKeySyncIdentifier] as? String)
        }.sorted { $0.uuid < $1.uuid }
        // Protect Pulse samples associated with any current workout, including another app's workout
        // and a workout crossing midnight into an approved day.
        let workoutDates = NSCompoundPredicate(orPredicateWithSubpredicates: windows.map {
            HKQuery.predicateForSamples(withStart: $0.0, end: $0.1, options: [])
        })
        let workouts = try await query(health, type: HKObjectType.workoutType(),
                                       predicate: workoutDates, limit: 1_000)
        var protected = Set<String>()
        for case let workout as HKWorkout in workouts {
            let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(from: workout),
                HKQuery.predicateForObjects(from: HKSource.default()),
            ])
            let associated = try await query(health, type: energy, predicate: predicate, limit: sampleLimit)
            protected.formUnion(associated.map { $0.uuid.uuidString })
        }
        return Snapshot(samples: samples, records: records, protectedUUIDs: protected)
    }

    private static func persistResult(mode: String, removed: [String], alreadyAbsent: Int,
                                       before: Snapshot, after: Snapshot, health: HKHealthStore) async throws {
        guard let plan = PulseEnergyCleanupPolicy.plan(records: after.records,
                protectedUUIDs: after.protectedUUIDs, sourceBundle: sourceBundle) else {
            throw RepairError.ambiguousRecords
        }
        let afterIDs = Set(after.records.map(\.uuid))
        let protectedBefore = Set(before.records.map(\.uuid)).intersection(before.protectedUUIDs)
        let foreignBefore = Set(before.records.filter { $0.sourceBundle != sourceBundle }.map(\.uuid))
        try persist(CurrentRecords(days: approvedDays, records: after.records,
                                   protectedUUIDs: after.protectedUUIDs.sorted()),
                    name: "pulse-energy-cleanup-current.json")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        var counts: [String: Int] = [:]
        for record in after.records {
            let day = formatter.string(from: Date(timeIntervalSince1970: record.startUnix))
            counts["\(day)|\(record.sourceBundle)", default: 0] += 1
        }
        var daily: [String: Double] = [:]
        let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!
        for (index, window) in try intervals().enumerated() {
            try progress(mode, phase: "reading total \(approvedDays[index])", removedCount: removed.count)
            let value: Double? = await withCheckedContinuation { continuation in
                let predicate = HKQuery.predicateForSamples(withStart: window.0, end: window.1, options: [])
                let query = HKStatisticsQuery(quantityType: energy, quantitySamplePredicate: predicate,
                                              options: .cumulativeSum) { _, statistics, error in
                    continuation.resume(returning: error == nil
                        ? statistics?.sumQuantity()?.doubleValue(for: .kilocalorie()) : nil)
                }
                health.execute(query)
            }
            if let value { daily[approvedDays[index]] = value }
        }
        let result = Result(mode: mode, removedUUIDs: removed, alreadyAbsentCount: alreadyAbsent,
            remainingRemovableCount: plan.remove.count,
            protectedRecordsPreserved: protectedBefore.isSubset(of: afterIDs),
            foreignRecordsPreserved: foreignBefore.isSubset(of: afterIDs),
            countsByDayAndSource: counts, dailyActiveKcal: daily, error: nil)
        try persist(result, name: resultName)
    }

    private static func file(_ name: String) throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        return caches.appendingPathComponent(name)
    }

    private static func backupFile(token: String, extension suffix: String) throws -> URL {
        guard UUID(uuidString: token) != nil, ["json", "archive"].contains(suffix) else {
            throw RepairError.invalidScope
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("PulseEnergyRepairs", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(token).\(suffix)")
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func progress(_ mode: String, phase: String, removedCount: Int) throws {
        operationMode = mode
        removedSoFar = removedCount
        try persist(Progress(mode: mode, phase: phase, removedCount: removedCount,
                             updatedUnix: Date().timeIntervalSince1970),
                    name: "pulse-energy-cleanup-progress.json")
    }

    private static func persist<T: Encodable>(_ value: T, name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        let destination = try file(name)
        try data.write(to: destination, options: .atomic)
        guard try Data(contentsOf: destination) == data else { throw RepairError.backupFailed }
    }
}
#endif
