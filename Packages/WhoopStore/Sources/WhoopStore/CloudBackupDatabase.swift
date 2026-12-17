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
    /// sleep windows, and raw/waveform blobs. Workout heart rate is one reading every 10 seconds
    /// (six per minute). Call only from the cloud snapshot prepare path — restore continues to use
    /// `preparePortableCopy` alone so legacy full archives stay intact.
    /// Build the cloud archive database by inserting the rows the slim profile keeps.
    ///
    /// The SQLite backup API would materialise a second full-size file and only then delete
    /// most of it. This writes the kept rows into a new database, so peak extra space is the
    /// archive itself. The live store is not modified. `preparePortableCopy` still has to run
    /// on the result to clear pairing identifiers and cursors.
    public static func exportSlimSnapshot(
        from sourcePath: String, to destinationPath: String,
        tracker: CloudBackupBuildTracker? = nil, tailSteps: Int = 0
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationPath) {
            try fm.removeItem(atPath: destinationPath)
        }
        for suffix in ["-wal", "-shm"] {
            try? fm.removeItem(atPath: destinationPath + suffix)
        }
        let destination = try DatabaseQueue(path: destinationPath)
        try WhoopStore.makeMigrator().migrate(destination)
        let destinationTables = try destination.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        }
        try destination.close()

        var config = Configuration()
        config.busyMode = .timeout(30)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
        }
        let source = try DatabaseQueue(path: sourcePath, configuration: config)
        let planned = try source.read { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'
                ORDER BY name
                """)
            return tables.filter { destinationTables.contains($0) && CloudBackupBuildStep.copying($0) != nil }
        }
        tracker?.prepare(copySteps: planned.count, tailSteps: tailSteps)
        tracker?.begin(.opening, path: destinationPath)
        tracker?.finish(path: destinationPath)
        try source.writeWithoutTransaction { db in
            tracker?.install(on: db)
            defer { tracker?.uninstall(from: db) }
            try db.execute(sql: "ATTACH DATABASE ? AS snap", arguments: [destinationPath])
            do {
                try db.execute(sql: "BEGIN IMMEDIATE")
                try copyKeptRows(planned, into: "snap", db: db, tracker: tracker, destinationPath: destinationPath)
                try db.execute(sql: "COMMIT")
            } catch {
                try? db.execute(sql: "ROLLBACK")
                try? db.execute(sql: "DETACH DATABASE snap")
                if tracker?.isCancelled() == true { throw CancellationError() }
                throw error
            }
            try db.execute(sql: "DETACH DATABASE snap")
        }
        try source.close()
    }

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

    /// ±60 s around each workout; one reading every 10 seconds.
    private static func slimWorkoutHeartRate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TEMP TABLE hrSample_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm INTEGER NOT NULL, synced INTEGER,
                PRIMARY KEY (deviceId, ts)
            )
            """)
        try sampleWorkoutHeartRate(db, into: "hrSample_keep", cutoff: nil, tracker: nil, path: "")
        try db.execute(sql: "DELETE FROM hrSample")
        try db.execute(sql: """
            INSERT INTO hrSample (deviceId, ts, bpm, synced)
            SELECT deviceId, ts, bpm, synced FROM hrSample_keep
            """)
        try db.execute(sql: "DROP TABLE hrSample_keep")

        try db.execute(sql: """
            CREATE TEMP TABLE ppgHrSample_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm REAL NOT NULL, conf REAL,
                PRIMARY KEY (deviceId, ts)
            )
            """)
        try sampleWorkoutPpgHeartRate(db, into: "ppgHrSample_keep", cutoff: nil, tracker: nil, path: "")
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

    /// Tables whose bytes the cloud archive drops entirely. Local retention does not use this;
    /// those tables already have their own row caps.
    static let heavyBlobTables: Set<String> = [
        "rawBatch", "ppgWaveformSample", "ecgWaveformSample", "v18AuxSample",
    ]

    /// Per-second streams dropped once they age out of the on-device hot window.
    /// Scores, sleep, workouts, and `metricSeries` are not in this list.
    static let agedScalarTables: [String] = [
        "spo2Sample", "skinTempSample", "respSample", "gravitySample",
        "stepSample", "sleepStateSample", "event", "battery",
    ]

    private static func copyKeptRows(
        _ planned: [String], into schema: String, db: Database, tracker: CloudBackupBuildTracker?,
        destinationPath: String
    ) throws {
        let destinationTables = try String.fetchAll(db, sql: """
            SELECT name FROM \(schema).sqlite_master WHERE type = 'table'
            """)
        for table in destinationTables where table != "grdb_migrations" && !table.hasPrefix("sqlite_") {
            try db.execute(sql: "DELETE FROM \(schema).\(quote(table))")
        }
        for table in planned {
            if tracker?.isCancelled() == true { throw CancellationError() }
            guard let step = CloudBackupBuildStep.copying(table) else { continue }
            tracker?.begin(step, path: destinationPath)
            switch table {
            case "hrSample":
                try sampleWorkoutHeartRate(db, into: "\(schema).hrSample", cutoff: nil, tracker: tracker, path: destinationPath)
            case "ppgHrSample":
                try sampleWorkoutPpgHeartRate(db, into: "\(schema).ppgHrSample", cutoff: nil, tracker: tracker, path: destinationPath)
            case "rrInterval":
                // Drive from the few sleep sessions. A filter over every RR row does not use
                // the (deviceId, ts) key and stalls the backup on a full history.
                try db.execute(sql: """
                    INSERT INTO \(schema).rrInterval
                    SELECT DISTINCT r.*
                    FROM main.sleepSession s
                    JOIN main.rrInterval r
                      ON r.deviceId = s.deviceId
                     AND r.ts BETWEEN (s.startTs - 1800) AND (s.endTs + 1800)
                    """)
            default:
                try db.execute(sql: """
                    INSERT INTO \(schema).\(quote(table))
                    SELECT * FROM main.\(quote(table))
                    """)
            }
            tracker?.finish(path: destinationPath)
        }
    }

    /// One heart-rate reading every 10 seconds inside each workout, widened by 60 seconds.
    /// Each slot is a primary-key seek for the first sample in that 10-second bin, so the copy
    /// does not read the other seconds. A workout longer than a day is limited to its first day.
    static let workoutSampleSeconds = 10
    static let maxSampledWorkoutSeconds = 24 * 60 * 60

    static func sampleWorkoutHeartRate(
        _ db: Database, into table: String, cutoff: Int?,
        tracker: CloudBackupBuildTracker?, path: String
    ) throws {
        try sampleWorkoutSeries(
            db, into: table, source: "hrSample",
            insertColumns: "deviceId, ts, bpm, synced",
            selectValues: "h.bpm, h.synced",
            cutoff: cutoff, tracker: tracker, path: path)
    }

    static func sampleWorkoutPpgHeartRate(
        _ db: Database, into table: String, cutoff: Int?,
        tracker: CloudBackupBuildTracker?, path: String
    ) throws {
        try sampleWorkoutSeries(
            db, into: table, source: "ppgHrSample",
            insertColumns: "deviceId, ts, bpm, conf",
            selectValues: "h.bpm, h.conf",
            cutoff: cutoff, tracker: tracker, path: path)
    }

    private static let sampleChunkSlots = 900

    private static func sampleWorkoutSeries(
        _ db: Database, into table: String, source: String,
        insertColumns: String, selectValues: String,
        cutoff: Int?, tracker: CloudBackupBuildTracker?, path: String
    ) throws {
        let spans = try Row.fetchAll(db, sql: """
            SELECT deviceId, startTs, endTs FROM main.workout
            WHERE deviceId IS NOT NULL AND endTs >= startTs
              AND (endTs - startTs) <= ?
            """, arguments: [maxSampledWorkoutSeconds])
        let limit = cutoff ?? Int.max
        guard !spans.isEmpty else { return }
        for (index, span) in spans.enumerated() {
            if tracker?.isCancelled() == true { throw CancellationError() }
            let deviceId: String = span["deviceId"]
            let startTs: Int = span["startTs"]
            let endTs: Int = span["endTs"]
            let first = ((startTs - 60) / workoutSampleSeconds) * workoutSampleSeconds
            let last = ((endTs + 60) / workoutSampleSeconds) * workoutSampleSeconds
            var slot = first
            while slot <= last {
                let chunkLast = min(last, slot + workoutSampleSeconds * (sampleChunkSlots - 1))
                try db.execute(sql: """
                    INSERT OR IGNORE INTO \(table) (\(insertColumns))
                    WITH RECURSIVE slot(ts) AS (
                        SELECT ? AS ts
                        UNION ALL
                        SELECT ts + \(workoutSampleSeconds) FROM slot
                        WHERE ts + \(workoutSampleSeconds) <= ?
                    )
                    SELECT ?, h.ts, \(selectValues)
                    FROM slot s
                    JOIN main.\(source) h ON h.deviceId = ? AND h.ts = (
                        SELECT MIN(h2.ts) FROM main.\(source) h2
                        WHERE h2.deviceId = ?
                          AND h2.ts >= s.ts AND h2.ts < s.ts + \(workoutSampleSeconds)
                          AND h2.ts < ?
                    )
                    """, arguments: [slot, chunkLast, deviceId, deviceId, deviceId, limit])
                slot = chunkLast + workoutSampleSeconds
            }
            tracker?.setIntraStep(Double(index + 1) / Double(spans.count), path: path)
        }
    }

    static func sleepWindowPredicate(table: String) -> String {
        """
        EXISTS (
            SELECT 1 FROM sleepSession s
            WHERE s.deviceId = \(table).deviceId
              AND \(table).ts BETWEEN (s.startTs - 1800) AND (s.endTs + 1800)
        )
        """
    }

    private static func quote(_ identifier: String) -> String {
        "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func tableExists(_ name: String, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            arguments: [name]
        ) ?? false
    }
}
