import Foundation
import GRDB

/// On-device retention for the unbounded per-second streams.
///
/// The most recent `hotWindowSeconds` stay at full resolution so a day can still be
/// recomputed and charted. Older heart rate keeps one reading every 10 seconds inside
/// workouts, the same sample the cloud archive stores, older RR stays only inside sleep, and the other
/// per-second streams are dropped. Scores, sleep sessions, workouts, and daily series
/// are left untouched. Blob tables keep their own row caps.
public enum LocalHistoryRetention {
    public static let hotWindowSeconds = 90 * 24 * 60 * 60

    @discardableResult
    public static func apply(_ db: Database, now: Int, hotWindowSeconds: Int = LocalHistoryRetention.hotWindowSeconds) throws -> Bool {
        let cutoff = now - hotWindowSeconds
        guard cutoff > 0 else { return false }
        let before = try Int.fetchOne(db, sql: "SELECT total_changes()") ?? 0
        try slimAgedHeartRate(db, cutoff: cutoff)
        try slimAgedPpgHeartRate(db, cutoff: cutoff)
        if try tableExists("rrInterval", db: db) {
            try db.execute(sql: """
                DELETE FROM rrInterval
                WHERE ts < ? AND NOT \(CloudBackupDatabase.sleepWindowPredicate(table: "rrInterval"))
                """, arguments: [cutoff])
        }
        for table in CloudBackupDatabase.agedScalarTables {
            guard try tableExists(table, db: db) else { continue }
            try db.execute(sql: "DELETE FROM \(table) WHERE ts < ?", arguments: [cutoff])
        }
        let after = try Int.fetchOne(db, sql: "SELECT total_changes()") ?? before
        return after != before
    }

    private static func slimAgedHeartRate(_ db: Database, cutoff: Int) throws {
        guard try tableExists("hrSample", db: db) else { return }
        try db.execute(sql: """
            CREATE TEMP TABLE hr_aged_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm INTEGER NOT NULL, synced INTEGER,
                PRIMARY KEY (deviceId, ts)
            )
            """)
        try CloudBackupDatabase.sampleWorkoutHeartRate(db, into: "hr_aged_keep", cutoff: cutoff, tracker: nil, path: "")
        try db.execute(sql: "DELETE FROM hrSample WHERE ts < ?", arguments: [cutoff])
        try db.execute(sql: """
            INSERT INTO hrSample (deviceId, ts, bpm, synced)
            SELECT deviceId, ts, bpm, synced FROM hr_aged_keep
            """)
        try db.execute(sql: "DROP TABLE hr_aged_keep")
    }

    private static func slimAgedPpgHeartRate(_ db: Database, cutoff: Int) throws {
        guard try tableExists("ppgHrSample", db: db) else { return }
        try db.execute(sql: """
            CREATE TEMP TABLE ppg_aged_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm REAL NOT NULL, conf REAL,
                PRIMARY KEY (deviceId, ts)
            )
            """)
        try CloudBackupDatabase.sampleWorkoutPpgHeartRate(db, into: "ppg_aged_keep", cutoff: cutoff, tracker: nil, path: "")
        try db.execute(sql: "DELETE FROM ppgHrSample WHERE ts < ?", arguments: [cutoff])
        try db.execute(sql: """
            INSERT INTO ppgHrSample (deviceId, ts, bpm, conf)
            SELECT deviceId, ts, bpm, conf FROM ppg_aged_keep
            """)
        try db.execute(sql: "DROP TABLE ppg_aged_keep")
    }

    private static func tableExists(_ name: String, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            arguments: [name]
        ) ?? false
    }
}
