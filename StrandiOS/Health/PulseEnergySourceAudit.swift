#if DEBUG && os(iOS)
import Foundation
import HealthKit

/// Request-gated, read-only comparison of HealthKit's merged and per-source active-energy totals.
/// Overlap predicates include workouts and samples crossing midnight into a requested day.
@MainActor
enum PulseEnergySourceAudit {
    private static let requestFilename = "pulse-energy-source-audit-request.json"
    private static let resultFilename = "pulse-energy-source-audit.json"
    private static let workoutLimit = 1_000
    private static var attemptedThisProcess = false

    private struct Request: Decodable, Sendable {
        let expiresUnix: Double
    }

    private struct StatisticsReport: Codable, Sendable {
        let kcal: Double?
        let error: String?
    }

    private struct SourceReport: Codable, Sendable {
        let sourceName: String
        let sourceBundle: String
        let kcal: Double?
        let error: String?
    }

    private struct WorkoutReport: Codable, Sendable {
        let uuid: String
        let startUnix: Double
        let endUnix: Double
        let activityType: UInt
        let durationSeconds: Double
        let sourceBundle: String
        let sourceName: String
        let energyKcal: Double?
        let externalUUID: String?
        let syncIdentifier: String?
    }

    private struct DayReport: Codable, Sendable {
        let day: String
        var merged: StatisticsReport?
        var separateBySourceError: String?
        var sources: [SourceReport]
        var sourceOnlyQueries: [SourceReport]
        var sourceOnlySkippedCount: Int
        var workouts: [WorkoutReport]
        var workoutQueryError: String?
        var workoutQueryCapped: Bool
    }

    private struct AuditReport: Codable, Sendable {
        let createdUnix: Double
        var status: String
        var days: [DayReport]
        var error: String?
    }

    private struct StatisticsRead {
        let statistics: HKStatistics?
        let error: String?
    }

    private struct WorkoutRead {
        let workouts: [HKWorkout]
        let error: String?
        let capped: Bool
    }

    /// Runs only when a short-lived request file is present. It never asks for permission or writes
    /// to HealthKit; callers can invoke this after the app's existing HealthKit authorization flow.
    static func captureIfRequested() async {
        guard !attemptedThisProcess,
              let caches = cachesDirectory(),
              FileManager.default.fileExists(atPath: caches.appendingPathComponent(requestFilename).path) else {
            return
        }
        attemptedThisProcess = true

        let createdUnix = Date().timeIntervalSince1970
        var report = AuditReport(createdUnix: createdUnix, status: "error", days: [], error: nil)
        do {
            let requestData = try Data(contentsOf: caches.appendingPathComponent(requestFilename))
            let request = try JSONDecoder().decode(Request.self, from: requestData)
            let nowUnix = Date().timeIntervalSince1970
            guard request.expiresUnix.isFinite,
                  nowUnix < request.expiresUnix,
                  request.expiresUnix <= nowUnix + 1_800 else {
                report.error = "request expiry must be in the future and no more than 30 minutes away"
                await persist(report, to: caches)
                return
            }
        } catch {
            report.error = "request file could not be decoded: \(error.localizedDescription)"
            await persist(report, to: caches)
            return
        }

        guard HKHealthStore.isHealthDataAvailable(),
              let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) else {
            report.error = "HealthKit or activeEnergyBurned is unavailable"
            await persist(report, to: caches)
            return
        }

        let days = requestedDays()
        report.status = "running"
        report.days = days.map { day in
            DayReport(day: day.label, merged: nil, separateBySourceError: nil, sources: [],
                      sourceOnlyQueries: [], sourceOnlySkippedCount: 0, workouts: [],
                      workoutQueryError: nil, workoutQueryCapped: false)
        }
        await persist(report, to: caches)

        let healthStore = HKHealthStore()
        for index in days.indices {
            let day = days[index]
            let datePredicate = HKQuery.predicateForSamples(
                withStart: day.start, end: day.end, options: []
            )

            let mergedRead = await readStatistics(
                healthStore, type: energyType, predicate: datePredicate, options: [.cumulativeSum]
            )
            report.days[index].merged = statisticsReport(mergedRead, unit: .kilocalorie())

            let separatedRead = await readStatistics(
                healthStore, type: energyType, predicate: datePredicate,
                options: [.cumulativeSum, .separateBySource]
            )
            if let error = separatedRead.error {
                report.days[index].separateBySourceError = error
            } else if let statistics = separatedRead.statistics {
                let sources = (statistics.sources ?? []).sorted {
                    if $0.bundleIdentifier != $1.bundleIdentifier {
                        return $0.bundleIdentifier < $1.bundleIdentifier
                    }
                    return $0.name < $1.name
                }
                report.days[index].sources = sources.map { source in
                    guard let quantity = statistics.sumQuantity(for: source) else {
                        return SourceReport(sourceName: source.name,
                                            sourceBundle: source.bundleIdentifier,
                                            kcal: nil, error: nil)
                    }
                    return SourceReport(sourceName: source.name,
                                        sourceBundle: source.bundleIdentifier,
                                        kcal: quantity.doubleValue(for: .kilocalorie()), error: nil)
                }

                // Query our source explicitly even if the merged statistics do not list it.
                let ownSource = HKSource.default()
                let directSources = [ownSource] + sources.filter { $0 != ownSource }
                let queriedSources = Array(directSources.prefix(10))
                report.days[index].sourceOnlySkippedCount = max(0, directSources.count - queriedSources.count)
                for source in queriedSources {
                    let sourcePredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                        datePredicate,
                        HKQuery.predicateForObjects(from: source),
                    ])
                    let sourceRead = await readStatistics(
                        healthStore, type: energyType, predicate: sourcePredicate, options: [.cumulativeSum]
                    )
                    let value = statisticsReport(sourceRead, unit: .kilocalorie())
                    report.days[index].sourceOnlyQueries.append(SourceReport(
                        sourceName: source.name, sourceBundle: source.bundleIdentifier,
                        kcal: value.kcal, error: value.error
                    ))
                }
            } else {
                report.days[index].separateBySourceError = "statistics query returned no result"
            }

            let workoutRead = await readWorkouts(healthStore, day: day, energyType: energyType)
            report.days[index].workouts = workoutRead.workouts.map { workout in
                let metadata = workout.metadata ?? [:]
                let workoutEnergy = workout.statistics(for: energyType)?.sumQuantity()?.doubleValue(for: .kilocalorie())
                    ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
                return WorkoutReport(
                    uuid: workout.uuid.uuidString,
                    startUnix: workout.startDate.timeIntervalSince1970,
                    endUnix: workout.endDate.timeIntervalSince1970,
                    activityType: workout.workoutActivityType.rawValue,
                    durationSeconds: workout.duration,
                    sourceBundle: workout.sourceRevision.source.bundleIdentifier,
                    sourceName: workout.sourceRevision.source.name,
                    energyKcal: workoutEnergy,
                    externalUUID: metadata[HKMetadataKeyExternalUUID] as? String,
                    syncIdentifier: metadata[HKMetadataKeySyncIdentifier] as? String
                )
            }
            report.days[index].workoutQueryError = workoutRead.error
            report.days[index].workoutQueryCapped = workoutRead.capped

            await persist(report, to: caches)
        }

        let hasQueryErrors = report.days.contains { day in
            day.merged?.error != nil || day.separateBySourceError != nil
                || day.sources.contains { $0.error != nil }
                || day.sourceOnlyQueries.contains { $0.error != nil }
                || day.workoutQueryError != nil || day.workoutQueryCapped
        }
        report.status = hasQueryErrors ? "error" : "complete"
        if hasQueryErrors {
            report.error = "one or more HealthKit reads failed or reached a result cap; see day-level errors"
        }
        await persist(report, to: caches)
    }

    private struct RequestedDay {
        let label: String
        let start: Date
        let end: Date
    }

    private static func requestedDays() -> [RequestedDay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return [("2026-11-12", 12), ("2026-11-15", 15)].compactMap { item in
            let (label, day) = item
            let components = DateComponents(year: 2026, month: 11, day: day)
            guard let start = calendar.date(from: components),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return RequestedDay(label: label, start: start, end: end)
        }
    }

    private static func readStatistics(_ healthStore: HKHealthStore, type: HKQuantityType,
                                       predicate: NSPredicate,
                                       options: HKStatisticsOptions) async -> StatisticsRead {
        await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate,
                                          options: options) { _, statistics, error in
                if let error {
                    continuation.resume(returning: StatisticsRead(
                        statistics: nil, error: "\(type.identifier) statistics query failed: \(error.localizedDescription)"
                    ))
                } else if let statistics {
                    continuation.resume(returning: StatisticsRead(statistics: statistics, error: nil))
                } else {
                    continuation.resume(returning: StatisticsRead(
                        statistics: nil, error: "\(type.identifier) statistics query returned no result"
                    ))
                }
            }
            healthStore.execute(query)
        }
    }

    private static func statisticsReport(_ read: StatisticsRead, unit: HKUnit) -> StatisticsReport {
        guard let statistics = read.statistics else {
            return StatisticsReport(kcal: nil, error: read.error ?? "statistics result unavailable")
        }
        guard let quantity = statistics.sumQuantity() else {
            // HealthKit returns nil for an empty cumulative sum; the query itself succeeded.
            return StatisticsReport(kcal: nil, error: nil)
        }
        return StatisticsReport(kcal: quantity.doubleValue(for: unit), error: nil)
    }

    private static func readWorkouts(_ healthStore: HKHealthStore, day: RequestedDay,
                                     energyType: HKQuantityType) async -> WorkoutRead {
        let predicate = HKQuery.predicateForSamples(withStart: day.start, end: day.end,
                                                     options: [])
        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: predicate,
                                      limit: workoutLimit,
                                      sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate,
                                                                         ascending: true)]) {
                _, samples, error in
                if let error {
                    continuation.resume(returning: WorkoutRead(workouts: [],
                        error: "workout query failed: \(error.localizedDescription)", capped: false))
                    return
                }
                guard let samples else {
                    continuation.resume(returning: WorkoutRead(workouts: [],
                        error: "workout query returned no result", capped: false))
                    return
                }
                let capped = samples.count >= workoutLimit
                let workouts = Array((samples as? [HKWorkout] ?? []).prefix(workoutLimit))
                    .filter { $0.startDate < day.end && $0.endDate > day.start }
                continuation.resume(returning: WorkoutRead(
                    workouts: workouts,
                    error: capped ? "workout query reached the 1000-record cap" : nil,
                    capped: capped
                ))
            }
            healthStore.execute(query)
        }
    }

    private static func cachesDirectory() -> URL? {
        try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
    }

    private static func persist(_ report: AuditReport, to caches: URL) async {
        let destination = caches.appendingPathComponent(resultFilename)
        await Task.detached(priority: .utility) {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(report)
                try data.write(to: destination, options: .atomic)
            } catch {
                NSLog("[PulseEnergySourceAudit] failed to write result JSON: %@", error.localizedDescription)
            }
        }.value
    }
}
#endif
