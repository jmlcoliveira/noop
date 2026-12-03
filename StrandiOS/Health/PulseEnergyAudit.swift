#if DEBUG && os(iOS)
import Foundation
import HealthKit

/// Temporary, read-only HealthKit audit for active-energy samples on two explicitly requested days.
/// This never requests authorization and never writes to HealthKit.
enum PulseEnergyAudit {
    private static let launchFlag = "--pulse-energy-audit"
    private static let sampleLimit = 50_000

    static var requested: Bool {
        ProcessInfo.processInfo.arguments.contains(launchFlag)
    }

    /// Keep regular HealthKit sync and writeback paused in the diagnostic build, including after a
    /// restart where launch arguments may have been cleared. This compile condition is only enabled
    /// for the temporary diagnostic build.
    static var suspendsHealthSync: Bool {
        #if PULSE_ENERGY_DIAGNOSTIC
        true
        #else
        requested
        #endif
    }

    private struct RequestedDay: Sendable {
        let text: String
        let start: Date
        let end: Date
    }

    private struct EnergyRecord: Encodable, Sendable {
        let uuid: String
        let startUnix: Double
        let endUnix: Double
        let kcal: Double
        let sourceBundle: String
        let sourceName: String
        let externalUUID: String?
        let syncIdentifier: String?
        let syncVersion: Int?
    }

    private struct AuditReport: Encodable, Sendable {
        let requestedDays: [String]
        let records: [EnergyRecord]
        /// True when HealthKit returned the full query limit; more records may have been truncated.
        let capped: Bool
        let error: String?
        let activeEnergySharingAuthorization: String?
        let workoutSharingAuthorization: String?
        let appBundleIdentifier: String
        let appVersion: String
        let appBuild: String
    }

    private struct QueryResult: Sendable {
        let records: [EnergyRecord]
        let capped: Bool
        let error: String?
    }

    /// Reads only ActiveEnergyBurned samples whose start dates fall on the two ISO dates following
    /// `--pulse-energy-audit`, interpreted as local calendar days. It fails closed on any other
    /// argument shape or invalid date.
    static func capture() async {
        let args = ProcessInfo.processInfo.arguments
        guard let flagIndex = args.firstIndex(of: launchFlag) else {
            await persist(errorReport(days: [], error: "missing audit flag"))
            return
        }

        let rawDays = Array(args.dropFirst(flagIndex + 1))
        guard rawDays.count == 2 else {
            await persist(errorReport(days: rawDays, error: "expected exactly two ISO dates"))
            return
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parsedDays = rawDays.compactMap { parseLocalDay($0, calendar: calendar) }
        guard parsedDays.count == 2 else {
            await persist(errorReport(days: rawDays, error: "invalid ISO calendar date"))
            return
        }
        let days = parsedDays

        guard HKHealthStore.isHealthDataAvailable(),
              let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) else {
            await persist(errorReport(days: rawDays, error: "HealthKit unavailable"))
            return
        }

        let workoutType = HKObjectType.workoutType()
        let healthStore = HKHealthStore()
        let energyAuthorization = authorizationName(healthStore.authorizationStatus(for: energyType))
        let workoutAuthorization = authorizationName(healthStore.authorizationStatus(for: workoutType))
        let dayPredicates = days.map {
            HKQuery.predicateForSamples(withStart: $0.start, end: $0.end, options: [.strictStartDate])
        }
        let predicate = NSCompoundPredicate(orPredicateWithSubpredicates: dayPredicates)
        let queryResult = await withCheckedContinuation { (continuation: CheckedContinuation<QueryResult, Never>) in
            let query = HKSampleQuery(
                sampleType: energyType,
                predicate: predicate,
                limit: sampleLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                guard error == nil else {
                    continuation.resume(returning: QueryResult(records: [], capped: false,
                                                               error: "HealthKit sample query failed"))
                    return
                }

                let quantities = (samples as? [HKQuantitySample]) ?? []
                let capped = quantities.count >= sampleLimit
                // Apply the local-day check again so boundary samples are never included even if
                // HealthKit's predicate returns an edge sample unexpectedly.
                let records = quantities
                    .filter { sample in days.contains { sample.startDate >= $0.start && sample.startDate < $0.end } }
                    .prefix(sampleLimit)
                    .map { sample in
                        let metadata = sample.metadata ?? [:]
                        return EnergyRecord(
                            uuid: sample.uuid.uuidString,
                            startUnix: sample.startDate.timeIntervalSince1970,
                            endUnix: sample.endDate.timeIntervalSince1970,
                            kcal: sample.quantity.doubleValue(for: .kilocalorie()),
                            sourceBundle: sample.sourceRevision.source.bundleIdentifier,
                            sourceName: sample.sourceRevision.source.name,
                            externalUUID: metadata[HKMetadataKeyExternalUUID] as? String,
                            syncIdentifier: metadata[HKMetadataKeySyncIdentifier] as? String,
                            syncVersion: metadata[HKMetadataKeySyncVersion] as? Int
                        )
                    }
                continuation.resume(returning: QueryResult(records: records, capped: capped, error: nil))
            }
            healthStore.execute(query)
        }

        let report = AuditReport(
            requestedDays: rawDays,
            records: queryResult.records,
            capped: queryResult.capped,
            error: queryResult.error,
            activeEnergySharingAuthorization: energyAuthorization,
            workoutSharingAuthorization: workoutAuthorization,
            appBundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        )
        await persist(report)
    }

    private static func parseLocalDay(_ value: String, calendar: Calendar) -> RequestedDay? {
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.isLenient = false
        formatter.dateFormat = "yyyy-MM-dd"
        guard let parsed = formatter.date(from: value), formatter.string(from: parsed) == value else { return nil }
        let start = calendar.startOfDay(for: parsed)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return RequestedDay(text: value, start: start, end: end)
    }

    private static func authorizationName(_ status: HKAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .sharingDenied: return "sharingDenied"
        case .sharingAuthorized: return "sharingAuthorized"
        @unknown default: return "unknown"
        }
    }

    private static func errorReport(days: [String], error: String) -> AuditReport {
        AuditReport(
            requestedDays: days,
            records: [],
            capped: false,
            error: error,
            activeEnergySharingAuthorization: nil,
            workoutSharingAuthorization: nil,
            appBundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        )
    }

    private static func persist(_ report: AuditReport) async {
        await Task.detached(priority: .utility) {
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory,
                                                        in: .userDomainMask,
                                                        appropriateFor: nil,
                                                        create: true)
                try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
                let destination = caches.appendingPathComponent("pulse-energy-readonly-audit.json")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(report)
                try data.write(to: destination, options: .atomic)
                NSLog("[PulseEnergyAudit] finished count=%d capped=%@", report.records.count, report.capped ? "true" : "false")
                if report.error != nil { NSLog("[PulseEnergyAudit] error") }
            } catch {
                NSLog("[PulseEnergyAudit] error saving audit")
            }
        }.value
    }
}
#endif
