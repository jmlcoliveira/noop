import GRDB
import XCTest
@testable import WhoopStore

final class CloudBackupDatabaseTests: XCTestCase {
    func testSnapshotReadsCommittedWALWhileWriterIsActive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let copied = directory.appendingPathComponent("copy.sqlite").path
        let secondCopy = directory.appendingPathComponent("second-copy.sqlite").path
        let pool = try DatabasePool(path: source)
        try await pool.write { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "CREATE TABLE t (v INTEGER); INSERT INTO t VALUES (42)")
        }

        let writerStarted = DispatchSemaphore(value: 0)
        let allowCommit = DispatchSemaphore(value: 0)
        let writer = Task.detached {
            try pool.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (43)")
                writerStarted.signal()
                _ = allowCommit.wait(timeout: .now() + 10)
            }
        }
        defer { allowCommit.signal() }
        XCTAssertEqual(writerStarted.wait(timeout: .now() + 5), .success)
        try CloudBackupDatabase.snapshot(from: source, to: copied)
        try CloudBackupDatabase.snapshot(from: source, to: secondCopy)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copied)),
                       try Data(contentsOf: URL(fileURLWithPath: secondCopy)))
        let queue = try DatabaseQueue(path: copied)
        let snapshotValues = try await queue.read { try Int.fetchAll($0, sql: "SELECT v FROM t ORDER BY v") }
        XCTAssertEqual(snapshotValues, [42])
        allowCommit.signal()
        try await writer.value
        let liveValues = try await pool.read { try Int.fetchAll($0, sql: "SELECT v FROM t ORDER BY v") }
        XCTAssertEqual(liveValues, [42, 43])
    }

    func testPortableCopyStripsLocalPairingAndCursorsOnlyFromCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let copied = directory.appendingPathComponent("copy.sqlite").path
        let store = try await WhoopStore(path: source)
        try await store.registryWriter.write { db in
            try db.execute(sql: "UPDATE pairedDevice SET peripheralId = 'local-phone' WHERE id = 'my-whoop'")
            try db.execute(sql: "INSERT INTO cursors VALUES ('strap_trim', 7)")
            try db.execute(sql: "INSERT INTO hrSample (deviceId, ts, bpm) VALUES ('my-whoop', 1000, 70)")
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', 1200, 1300, 'running', 'manual')
                """)
        }

        try CloudBackupDatabase.snapshot(from: source, to: copied)
        XCTAssertEqual(try CloudBackupDatabase.preparePortableCopy(at: copied), 1200)
        let repeated = directory.appendingPathComponent("repeated.sqlite")
        try CloudBackupDatabase.snapshot(from: source, to: repeated.path)
        XCTAssertEqual(try CloudBackupDatabase.preparePortableCopy(at: repeated.path), 1200)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copied)), try Data(contentsOf: repeated))
        let portable = try DatabaseQueue(path: copied)
        let local = store.registryWriter
        for (database, expectedPeripheral, expectedCursor) in [
            (portable as any DatabaseReader, nil as String?, nil as Int?),
            (local as any DatabaseReader, "local-phone", 7),
        ] {
            let (peripheral, cursor, heartRate) = try await database.read { db in
                let peripheral = try String.fetchOne(db, sql: "SELECT peripheralId FROM pairedDevice WHERE id = 'my-whoop'")
                let cursor = try Int.fetchOne(db, sql: "SELECT value FROM cursors WHERE name = 'strap_trim'")
                let heartRate = try Int.fetchOne(db, sql: "SELECT bpm FROM hrSample WHERE ts = 1000")
                return (peripheral, cursor, heartRate)
            }
            XCTAssertEqual(peripheral, expectedPeripheral)
            XCTAssertEqual(cursor, expectedCursor)
            XCTAssertEqual(heartRate, 70)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied + "-wal"))
        XCTAssertNil(DatabaseIntegrity.quickCheckFailure(atPath: copied))
    }

    func testSlimForCloudArchiveSamplesWorkoutHRAndClearsHeavyBlobs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let copied = directory.appendingPathComponent("copy.sqlite").path
        let store = try await WhoopStore(path: source)

        // Workout window: 1_000_000 … 1_001_200 (20 min). Dense 1 Hz HR across the day.
        let workoutStart = 1_000_000
        let workoutEnd = 1_001_200
        let sleepStart = 900_000
        let sleepEnd = 928_800
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source, avgHr, maxHr)
                VALUES ('my-whoop', ?, ?, 'running', 'manual', 140, 170)
                """, arguments: [workoutStart, workoutEnd])
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source, avgHr)
                VALUES ('my-whoop', ?, ?, 'cycling', 'manual', 130)
                """, arguments: [workoutStart + 10_000, workoutEnd + 10_000])
            try db.execute(sql: """
                INSERT INTO sleepSession (deviceId, startTs, endTs, efficiency)
                VALUES ('my-whoop', ?, ?, 0.9)
                """, arguments: [sleepStart, sleepEnd])
            try db.execute(sql: """
                INSERT INTO dailyMetric (deviceId, day, recovery, strain)
                VALUES ('my-whoop', '2024-01-15', 66, 12.5)
                """)

            // Day HR far from workouts (must disappear after slim).
            for ts in stride(from: 800_000, through: 800_120, by: 1) {
                try db.execute(sql: """
                    INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', ?, 72, 1)
                    """, arguments: [ts])
            }
            // Workout HR at 1 Hz across the padded window (must collapse to ~30 s buckets).
            for ts in stride(from: workoutStart - 60, through: workoutEnd + 60, by: 1) {
                try db.execute(sql: """
                    INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', ?, 150, 1)
                    """, arguments: [ts])
                try db.execute(sql: """
                    INSERT INTO ppgHrSample (deviceId, ts, bpm, conf) VALUES ('my-whoop', ?, 149.5, 0.8)
                    """, arguments: [ts])
            }
            // RR inside sleep, at the ±30 min edge, and far outside.
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced)
                VALUES ('my-whoop', ?, 800, 0, 0)
                """, arguments: [sleepStart + 60])
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced)
                VALUES ('my-whoop', ?, 810, 0, 0)
                """, arguments: [sleepEnd + 1_800])
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced)
                VALUES ('my-whoop', ?, 820, 0, 0)
                """, arguments: [sleepEnd + 1_801])
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced)
                VALUES ('my-whoop', ?, 830, 0, 0)
                """, arguments: [sleepStart - 1_801])

            try db.execute(sql: """
                INSERT INTO rawBatch (batchId, deviceId, capturedAt, deviceClockRef, wallClockRef,
                                     startTs, endTs, frameCount, byteSize, framesBlob)
                VALUES ('b1', 'my-whoop', 1, 1, 1, 1, 2, 1, 4, X'01020304')
                """)
            try db.execute(sql: """
                INSERT INTO ppgWaveformSample (deviceId, ts, samples, burstIndex, baseCode)
                VALUES ('my-whoop', 1, X'0102', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO ecgWaveformSample (deviceId, ts, sequence, record)
                VALUES ('my-whoop', 1, 0, X'0102')
                """)
            try db.execute(sql: """
                INSERT INTO v18AuxSample (deviceId, ts, fields) VALUES ('my-whoop', 1, X'0102')
                """)
            try db.execute(sql: "UPDATE pairedDevice SET peripheralId = 'local-phone' WHERE id = 'my-whoop'")
            try db.execute(sql: "INSERT INTO cursors VALUES ('strap_trim', 7)")
        }

        try CloudBackupDatabase.snapshot(from: source, to: copied)
        _ = try CloudBackupDatabase.preparePortableCopy(at: copied)
        try CloudBackupDatabase.slimForCloudArchive(at: copied)

        let slim = try DatabaseQueue(path: copied)
        let snapshot = try await slim.read { db -> (
            hrCount: Int, dayHR: Int, ppgCount: Int, rrCount: Int, rrOutside: Int,
            raw: Int, ppgWave: Int, ecg: Int, v18: Int, workouts: Int, recovery: Double?,
            peripheral: String?, cursor: Int?, maxGap: Int?
        ) in
            let hrCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM hrSample") ?? 0
            let dayHR = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM hrSample WHERE ts BETWEEN 800000 AND 800120
                """) ?? 0
            let ppgCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ppgHrSample") ?? 0
            let rrCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rrInterval") ?? 0
            let rrOutside = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM rrInterval
                WHERE ts IN (?, ?)
                """, arguments: [sleepEnd + 1_801, sleepStart - 1_801]) ?? 0
            let raw = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rawBatch") ?? 0
            let ppgWave = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ppgWaveformSample") ?? 0
            let ecg = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ecgWaveformSample") ?? 0
            let v18 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM v18AuxSample") ?? 0
            let workouts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workout") ?? 0
            let recovery = try Double.fetchOne(db, sql: """
                SELECT recovery FROM dailyMetric WHERE day = '2024-01-15'
                """)
            let peripheral = try String.fetchOne(db, sql: """
                SELECT peripheralId FROM pairedDevice WHERE id = 'my-whoop'
                """)
            let cursor = try Int.fetchOne(db, sql: "SELECT value FROM cursors WHERE name = 'strap_trim'")
            let maxGap = try Int.fetchOne(db, sql: """
                SELECT MAX(gap) FROM (
                    SELECT ts - LAG(ts) OVER (ORDER BY ts) AS gap
                    FROM hrSample WHERE ts BETWEEN ? AND ?
                )
                """, arguments: [workoutStart - 60, workoutEnd + 60])
            return (hrCount, dayHR, ppgCount, rrCount, rrOutside, raw, ppgWave, ecg, v18,
                    workouts, recovery, peripheral, cursor, maxGap)
        }

        // Dense 1 Hz workout window (±60 s pad ≈ 1_321 samples) collapses to ~30 s density.
        XCTAssertLessThan(snapshot.hrCount, 100)
        XCTAssertGreaterThan(snapshot.hrCount, 20)
        XCTAssertEqual(snapshot.dayHR, 0)
        XCTAssertEqual(snapshot.ppgCount, snapshot.hrCount)
        XCTAssertEqual(snapshot.rrCount, 2)
        XCTAssertEqual(snapshot.rrOutside, 0)
        XCTAssertEqual(snapshot.raw, 0)
        XCTAssertEqual(snapshot.ppgWave, 0)
        XCTAssertEqual(snapshot.ecg, 0)
        XCTAssertEqual(snapshot.v18, 0)
        XCTAssertEqual(snapshot.workouts, 2)
        XCTAssertEqual(snapshot.recovery, 66)
        XCTAssertNil(snapshot.peripheral)
        XCTAssertNil(snapshot.cursor)
        if let gap = snapshot.maxGap {
            XCTAssertGreaterThanOrEqual(gap, 25)
            XCTAssertLessThanOrEqual(gap, 35)
        }
        XCTAssertNil(DatabaseIntegrity.quickCheckFailure(atPath: copied))
    }

    func testPreparePortableCopyAloneDoesNotSlimHeartRate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let copied = directory.appendingPathComponent("copy.sqlite").path
        let store = try await WhoopStore(path: source)
        try await store.registryWriter.write { db in
            for ts in [1000, 2000, 3000] {
                try db.execute(sql: """
                    INSERT INTO hrSample (deviceId, ts, bpm) VALUES ('my-whoop', ?, 70)
                    """, arguments: [ts])
            }
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', 1500, 1600, 'running', 'manual')
                """)
        }
        try CloudBackupDatabase.snapshot(from: source, to: copied)
        _ = try CloudBackupDatabase.preparePortableCopy(at: copied)
        let portable = try DatabaseQueue(path: copied)
        let count = try await portable.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM hrSample") ?? 0
        }
        XCTAssertEqual(count, 3)
    }

    func testExportSlimSnapshotMatchesPostCopySlim() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let copied = directory.appendingPathComponent("copy.sqlite").path
        let exported = directory.appendingPathComponent("export.sqlite").path
        let store = try await WhoopStore(path: source)
        let workoutStart = 1_000_000
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', ?, ?, 'running', 'manual')
                """, arguments: [workoutStart, workoutStart + 90])
            try db.execute(sql: """
                INSERT INTO sleepSession (deviceId, startTs, endTs) VALUES ('my-whoop', 900000, 901000)
                """)
            try db.execute(sql: """
                INSERT INTO dailyMetric (deviceId, day, recovery) VALUES ('my-whoop', '2024-01-15', 66)
                """)
            for ts in [800_000, workoutStart, workoutStart + 1, workoutStart + 40] {
                try db.execute(sql: """
                    INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', ?, 120, 1)
                    """, arguments: [ts])
            }
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced) VALUES ('my-whoop', 900100, 800, 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced) VALUES ('my-whoop', 100, 800, 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO rawBatch (batchId, deviceId, capturedAt, deviceClockRef, wallClockRef,
                                     startTs, endTs, frameCount, byteSize, framesBlob)
                VALUES ('b1', 'my-whoop', 1, 1, 1, 1, 2, 1, 4, X'01020304')
                """)
        }

        try CloudBackupDatabase.snapshot(from: source, to: copied)
        _ = try CloudBackupDatabase.preparePortableCopy(at: copied)
        try CloudBackupDatabase.slimForCloudArchive(at: copied)
        try CloudBackupDatabase.exportSlimSnapshot(from: source, to: exported)
        _ = try CloudBackupDatabase.preparePortableCopy(at: exported)

        let left = try await heartRateRows(at: copied)
        let right = try await heartRateRows(at: exported)
        XCTAssertEqual(left.map { "\($0.ts):\($0.bpm)" }, right.map { "\($0.ts):\($0.bpm)" })
        XCTAssertFalse(right.contains { $0.ts == 800_000 })
        let exportedQueue = try DatabaseQueue(path: exported)
        let (rr, raw, recovery) = try await exportedQueue.read { db in
            let rr = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rrInterval") ?? 0
            let raw = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rawBatch") ?? 0
            let recovery = try Double.fetchOne(db, sql: "SELECT recovery FROM dailyMetric")
            return (rr, raw, recovery)
        }
        XCTAssertEqual(rr, 1)
        XCTAssertEqual(raw, 0)
        XCTAssertEqual(recovery, 66)
        let live = try await store.registryWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM hrSample") ?? 0
        }
        XCTAssertEqual(live, 4)
    }

    func testLocalRetentionKeepsRecentSamplesAndSlimsOlderHeartRate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await WhoopStore(path: directory.appendingPathComponent("source.sqlite").path)
        let now = 20_000_000
        let recent = now - 3_600
        let old = now - LocalHistoryRetention.hotWindowSeconds - 86_400
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', ?, ?, 'running', 'manual')
                """, arguments: [old, old + 90])
            try db.execute(sql: """
                INSERT INTO sleepSession (deviceId, startTs, endTs) VALUES ('my-whoop', ?, ?)
                """, arguments: [old - 5_000, old - 4_000])
            try db.execute(sql: """
                INSERT INTO dailyMetric (deviceId, day, recovery) VALUES ('my-whoop', '2020-01-01', 50)
                """)
            for ts in [old - 100_000, old, old + 1, old + 40, recent, recent + 1] {
                try db.execute(sql: """
                    INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', ?, 110, 1)
                    """, arguments: [ts])
            }
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, seq, synced) VALUES
                ('my-whoop', ?, 800, 0, 0), ('my-whoop', ?, 810, 0, 0), ('my-whoop', ?, 820, 0, 0)
                """, arguments: [old - 4_500, old - 100_000, recent])
            try db.execute(sql: """
                INSERT INTO spo2Sample (deviceId, ts, red, ir, synced) VALUES
                ('my-whoop', ?, 1, 1, 0), ('my-whoop', ?, 1, 1, 0)
                """, arguments: [old, recent])
        }

        try await store.retainLocalHistory(now: now)
        let rows = try await store.registryWriter.read { db -> (hr: [Int], rr: Int, spo2: Int, recovery: Double?) in
            let hr = try Int.fetchAll(db, sql: "SELECT ts FROM hrSample ORDER BY ts")
            let rr = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rrInterval") ?? 0
            let spo2 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM spo2Sample") ?? 0
            let recovery = try Double.fetchOne(db, sql: "SELECT recovery FROM dailyMetric")
            return (hr, rr, spo2, recovery)
        }
        XCTAssertFalse(rows.hr.contains(old - 100_000))
        XCTAssertTrue(rows.hr.contains(old) || rows.hr.contains(old + 1) || rows.hr.contains(old + 40))
        XCTAssertLessThan(rows.hr.filter { $0 < recent }.count, 3)
        XCTAssertTrue(rows.hr.contains(recent))
        XCTAssertTrue(rows.hr.contains(recent + 1))
        XCTAssertEqual(rows.rr, 2)
        XCTAssertEqual(rows.spo2, 1)
        XCTAssertEqual(rows.recovery, 50)
    }

    func testOverlappingWorkoutsDoNotAverageAHeartRateSampleTwice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let exported = directory.appendingPathComponent("export.sqlite").path
        let store = try await WhoopStore(path: source)
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source) VALUES
                ('my-whoop', 900, 1100, 'running', 'manual'),
                ('my-whoop', 900, 940, 'cycling', 'manual')
                """)
            try db.execute(sql: """
                INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES
                ('my-whoop', 1000, 100, 1),
                ('my-whoop', 1010, 200, 1),
                ('my-whoop', 9000, 180, 1)
                """)
        }
        try CloudBackupDatabase.exportSlimSnapshot(from: source, to: exported)
        let rows = try await heartRateRows(at: exported)
        XCTAssertEqual(rows.map { "\($0.ts):\($0.bpm)" }, ["1000:150"])
    }

    func testExportSlimSnapshotReportsTheStepItIsOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.sqlite").path
        let exported = directory.appendingPathComponent("export.sqlite").path
        let store = try await WhoopStore(path: source)
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', 1000, 1100, 'running', 'manual')
                """)
            try db.execute(sql: """
                INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', 1000, 120, 1)
                """)
            try db.execute(sql: """
                INSERT INTO rawBatch (batchId, deviceId, capturedAt, deviceClockRef, wallClockRef,
                                     startTs, endTs, frameCount, byteSize, framesBlob)
                VALUES ('b1', 'my-whoop', 1, 1, 1, 1, 2, 1, 4, X'01020304')
                """)
        }
        let box = ProgressBox()
        let tracker = CloudBackupBuildTracker(onUpdate: { box.add($0) })
        try CloudBackupDatabase.exportSlimSnapshot(from: source, to: exported, tracker: tracker, tailSteps: 0)
        let steps = box.steps
        XCTAssertTrue(steps.contains(.heartRate))
        XCTAssertTrue(steps.contains(.scores))
        XCTAssertFalse(steps.isEmpty)
        XCTAssertEqual(box.events.last?.completed, box.events.last?.total)
        XCTAssertEqual(box.events.last?.fraction ?? -1, 1, accuracy: 0.001)
        XCTAssertTrue(box.events.allSatisfy { $0.fraction <= 1 })
        let completed = box.events.map(\.completed)
        XCTAssertEqual(completed, completed.sorted())
    }

    private func heartRateRows(at path: String) async throws -> [(ts: Int, bpm: Int)] {
        let queue = try DatabaseQueue(path: path)
        return try await queue.read { db in
            try Row.fetchAll(db, sql: "SELECT ts, bpm FROM hrSample ORDER BY ts").map {
                (ts: $0["ts"] as Int, bpm: $0["bpm"] as Int)
            }
        }
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CloudBackupBuildProgress] = []

    func add(_ progress: CloudBackupBuildProgress) {
        lock.lock()
        stored.append(progress)
        lock.unlock()
    }

    var events: [CloudBackupBuildProgress] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var steps: [CloudBackupBuildStep] { events.map(\.step) }
}
