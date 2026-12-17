import Foundation
import GRDB
import SQLite3

/// One visible stage of building a cloud archive. The app maps these to the on-screen label.
public enum CloudBackupBuildStep: Sendable, Equatable {
    case opening
    case heartRate
    case estimatedHeartRate
    case sleepIntervals
    case scores
    case measurements
    case history
    case checking
    case packing
    case compressing
    case finishing

    /// The label for one copied table, or nil when that table is omitted from the archive.
    public static func copying(_ table: String) -> CloudBackupBuildStep? {
        switch table {
        case "hrSample": return .heartRate
        case "ppgHrSample": return .estimatedHeartRate
        case "rrInterval": return .sleepIntervals
        case "sleepSession", "dailyMetric", "workout", "journal", "metricSeries", "scoreInputProvenance":
            return .scores
        case "spo2Sample", "skinTempSample", "respSample", "gravitySample",
             "stepSample", "sleepStateSample", "event", "battery":
            return .measurements
        case "grdb_migrations": return nil
        case let name where CloudBackupDatabase.heavyBlobTables.contains(name): return nil
        default: return .history
        }
    }
}

/// How far an archive build has got. `fraction` moves during a long table, not only when the table finishes.
public struct CloudBackupBuildProgress: Sendable, Equatable {
    public var step: CloudBackupBuildStep
    public var completed: Int
    public var total: Int
    public var intraStep: Double
    public var bytesWritten: Int64

    public var fraction: Double {
        guard total > 0 else { return 0 }
        let raw = (Double(completed) + min(max(intraStep, 0), 0.999)) / Double(total)
        return min(1, max(0, raw))
    }

    public init(step: CloudBackupBuildStep, completed: Int, total: Int, intraStep: Double, bytesWritten: Int64) {
        self.step = step
        self.completed = completed
        self.total = total
        self.intraStep = intraStep
        self.bytesWritten = bytesWritten
    }
}

/// Collects archive-build progress. Callbacks run on the database thread and must not touch that database.
public final class CloudBackupBuildTracker: @unchecked Sendable {
    private let onUpdate: @Sendable (CloudBackupBuildProgress) -> Void
    private let isCancelledFlag: @Sendable () -> Bool
    private let lock = NSLock()
    private var completed = 0
    private var total = 1
    private var step: CloudBackupBuildStep = .opening
    private var ticks = 0
    private var path = ""
    private var lastReport = Date.distantPast
    /// Set while a step reports real progress, such as workouts sampled so far.
    private var pinnedIntra: Double?

    public init(
        onUpdate: @escaping @Sendable (CloudBackupBuildProgress) -> Void,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.onUpdate = onUpdate
        self.isCancelledFlag = isCancelled
    }

    public func isCancelled() -> Bool { isCancelledFlag() }

    /// `tailSteps` are the packing stages that run after the row copy, so the bar does not hit 100% early.
    public func prepare(copySteps: Int, tailSteps: Int) {
        lock.lock()
        total = max(1, copySteps + 1 + tailSteps)
        lock.unlock()
    }

    public func begin(_ step: CloudBackupBuildStep, path: String) {
        lock.lock()
        self.step = step
        self.path = path
        ticks = 0
        pinnedIntra = nil
        lock.unlock()
        publish(force: true)
    }

    public func finish(path: String) {
        lock.lock()
        self.path = path
        completed += 1
        ticks = 0
        pinnedIntra = nil
        lock.unlock()
        publish(force: true)
    }

    /// `value` is how far through the current step the work is, from 0 to 1.
    public func setIntraStep(_ value: Double, path: String) {
        lock.lock()
        self.path = path
        pinnedIntra = min(0.9, max(0, value))
        lock.unlock()
        publish(force: true)
    }

    func install(on db: Database) {
        guard let connection = db.sqliteConnection else { return }
        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        sqlite3_progress_handler(connection, 8_000, cloudBackupBuildProgress, unmanaged)
    }

    func uninstall(from db: Database) {
        guard let connection = db.sqliteConnection else { return }
        sqlite3_progress_handler(connection, 0, nil, nil)
    }

    fileprivate func noteTick() -> Int32 {
        if isCancelledFlag() { return 1 }
        lock.lock()
        ticks += 1
        let due = ticks == 1 || ticks.isMultiple(of: 4)
        lock.unlock()
        if due { publish(force: false) }
        return 0
    }

    private func publish(force: Bool) {
        let now = Date()
        lock.lock()
        if !force, now.timeIntervalSince(lastReport) < 0.25 {
            lock.unlock()
            return
        }
        lastReport = now
        let size = Self.fileSize(path)
        let intra = pinnedIntra ?? (ticks == 0 ? 0 : min(0.9, 1 - exp(-Double(ticks) / 24)))
        let progress = CloudBackupBuildProgress(
            step: step, completed: completed, total: total, intraStep: intra, bytesWritten: size)
        lock.unlock()
        onUpdate(progress)
    }

    private static func fileSize(_ path: String) -> Int64 {
        guard !path.isEmpty else { return 0 }
        let value = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        return value ?? 0
    }
}

private func cloudBackupBuildProgress(_ pointer: UnsafeMutableRawPointer?) -> Int32 {
    guard let pointer else { return 0 }
    return Unmanaged<CloudBackupBuildTracker>.fromOpaque(pointer).takeUnretainedValue().noteTick()
}
