import Foundation
import GRDB

/// SQLite operations for a portable Pulse backup. The local store schema is unchanged.
public enum CloudBackupDatabase {
    /// Copy one committed database view, including pages in the WAL. Other connections
    /// may keep reading and recording while SQLite reads the source transaction.
    public static func snapshot(from sourcePath: String, to destinationPath: String) throws {
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        let source = try DatabaseQueue(path: sourcePath, configuration: config)
        let destination = try DatabaseQueue(path: destinationPath)
        try source.backup(to: destination)
        try destination.close()
        try source.close()
    }

    /// Check that the database can open on this version and apply pending migrations while it
    /// is still staged. Remove phone-local state before the staged file becomes portable.
    public static func preparePortableCopy(at path: String) throws -> Int? {
        let database = try DatabaseQueue(path: path)
        let migrator = WhoopStore.makeMigrator()
        try database.read { db in
            let applied = try migrator.appliedIdentifiers(db)
            guard !applied.isEmpty, applied == Set(migrator.migrations.prefix(applied.count)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        try migrator.migrate(database)
        let latestWorkoutStart = try database.write { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
            try db.execute(sql: "UPDATE pairedDevice SET peripheralId = NULL WHERE peripheralId IS NOT NULL")
            try db.execute(sql: "DELETE FROM cursors")
            return try Int.fetchOne(db, sql: "SELECT MAX(startTs) FROM workout")
        }
        // The staged database must be standalone when it is moved into place.
        try database.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
        }
        try database.close()
        return latestWorkoutStart
    }

    /// Shrink a staged portable copy for Pulse cloud upload only.
    ///
    /// Keeps scored summaries and dense vitals; drops full-day HR outside workouts, RR outside
    /// sleep windows, and raw/waveform blobs. Timestamps in this store are Unix seconds, so the
    /// 30 s HR buckets use `ts / 30` (not milliseconds). Call only from the cloud snapshot prepare
    /// path — restore continues to use `preparePortableCopy` alone so legacy full archives stay intact.
    public static func slimForCloudArchive(at path: String) throws {
        let database = try DatabaseQueue(path: path)
        try database.write { db in
            try slimWorkoutHeartRate(db)
            try slimSleepWindowRR(db)
            try clearHeavyBlobs(db)
        }
        // VACUUM cannot run inside a write transaction; DELETE journal mode was already set by
        // preparePortableCopy so the file can shrink without a WAL rewrite.
        try database.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
        }
        try database.close()

        let vacuumQueue = try DatabaseQueue(path: path)
        try vacuumQueue.vacuum()
        try vacuumQueue.close()
    }

    /// ±60 s around each workout; one averaged row per device and 30 s bucket.
    private static func slimWorkoutHeartRate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TEMP TABLE hr_buckets AS
            SELECT h.deviceId AS deviceId,
                   (h.ts / 30) AS bucket,
                   MIN(h.ts) AS ts,
                   CAST(ROUND(AVG(CAST(h.bpm AS REAL))) AS INTEGER) AS bpm
            FROM hrSample h
            WHERE EXISTS (
                SELECT 1 FROM workout w
                WHERE w.deviceId = h.deviceId
                  AND h.ts BETWEEN (w.startTs - 60) AND (w.endTs + 60)
            )
            GROUP BY h.deviceId, (h.ts / 30)
            """)
        try db.execute(sql: """
            CREATE TEMP TABLE hrSample_keep AS
            SELECT b.deviceId AS deviceId, b.ts AS ts, b.bpm AS bpm, h.synced AS synced
            FROM hr_buckets b
            JOIN hrSample h ON h.deviceId = b.deviceId AND h.ts = b.ts
            """)
        try db.execute(sql: "DELETE FROM hrSample")
        try db.execute(sql: """
            INSERT INTO hrSample (deviceId, ts, bpm, synced)
            SELECT deviceId, ts, bpm, synced FROM hrSample_keep
            """)
        try db.execute(sql: "DROP TABLE hrSample_keep")
        try db.execute(sql: "DROP TABLE hr_buckets")

        try db.execute(sql: """
            CREATE TEMP TABLE ppgHrSample_keep AS
            SELECT h.deviceId AS deviceId,
                   MIN(h.ts) AS ts,
                   AVG(h.bpm) AS bpm,
                   AVG(h.conf) AS conf
            FROM ppgHrSample h
            WHERE EXISTS (
                SELECT 1 FROM workout w
                WHERE w.deviceId = h.deviceId
                  AND h.ts BETWEEN (w.startTs - 60) AND (w.endTs + 60)
            )
            GROUP BY h.deviceId, (h.ts / 30)
            """)
        try db.execute(sql: "DELETE FROM ppgHrSample")
        try db.execute(sql: """
            INSERT INTO ppgHrSample (deviceId, ts, bpm, conf)
            SELECT deviceId, ts, bpm, conf FROM ppgHrSample_keep
            """)
        try db.execute(sql: "DROP TABLE ppgHrSample_keep")
    }

    /// Keep RR only inside sleep sessions with ±30 min padding (1_800 s).
    private static func slimSleepWindowRR(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM rrInterval
            WHERE NOT EXISTS (
                SELECT 1 FROM sleepSession s
                WHERE s.deviceId = rrInterval.deviceId
                  AND rrInterval.ts BETWEEN (s.startTs - 1800) AND (s.endTs + 1800)
            )
            """)
    }

    private static func clearHeavyBlobs(_ db: Database) throws {
        for table in ["rawBatch", "ppgWaveformSample", "ecgWaveformSample", "v18AuxSample"] {
            if try tableExists(table, db: db) {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
    }

    private static func tableExists(_ name: String, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            arguments: [name]
        ) ?? false
    }
}
