package com.noop.data

import android.content.Context
import androidx.sqlite.db.SupportSQLiteDatabase

/**
 * Twin of Swift `LocalHistoryRetention`. Keeps 90 days of per-second samples, keeps one older
 * workout heart-rate reading every 10 seconds, keeps older RR only inside sleep, and drops the
 * other aged per-second streams. Scores, sleep, workouts, and daily series stay.
 */
object LocalHistoryRetention {
    const val HOT_WINDOW_SECONDS = 90 * 24 * 60 * 60
    private const val SAMPLE_SECONDS = 10L
    private const val MAX_SAMPLED_WORKOUT_SECONDS = 24L * 60L * 60L
    private const val CHUNK_SLOTS = 900L
    private const val PREFS = "pulse.historyRetention"
    private const val LAST_AT = "lastAt"
    private const val INTERVAL_MS = 20L * 60L * 60L * 1000L

    private val agedScalarTables = listOf(
        "spo2Sample", "skinTempSample", "respSample", "gravitySample",
        "stepSample", "sleepStateSample", "event", "battery",
    )

    fun runIfDue(context: Context) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val nowMs = System.currentTimeMillis()
        if (nowMs - prefs.getLong(LAST_AT, 0L) < INTERVAL_MS) return
        val db = WhoopDatabase.get(context).openHelper.writableDatabase
        db.beginTransaction()
        val changed = try {
            val didChange = apply(db, nowMs / 1000L)
            db.setTransactionSuccessful()
            didChange
        } finally {
            db.endTransaction()
        }
        if (changed) db.execSQL("VACUUM")
        prefs.edit().putLong(LAST_AT, System.currentTimeMillis()).apply()
    }

    fun apply(
        db: SupportSQLiteDatabase,
        nowSeconds: Long,
        hotWindowSeconds: Long = HOT_WINDOW_SECONDS.toLong(),
    ): Boolean {
        val cutoff = nowSeconds - hotWindowSeconds
        if (cutoff <= 0L) return false
        val before = changes(db)
        slimAgedHeartRate(db, cutoff)
        slimAgedPpgHeartRate(db, cutoff)
        if (tableExists(db, "rrInterval")) {
            db.execSQL(
                """
                DELETE FROM rrInterval
                WHERE ts < ? AND NOT EXISTS (
                    SELECT 1 FROM sleepSession s
                    WHERE s.deviceId = rrInterval.deviceId
                      AND rrInterval.ts BETWEEN (s.startTs - 1800) AND (s.endTs + 1800)
                )
                """.trimIndent(),
                arrayOf(cutoff),
            )
        }
        for (table in agedScalarTables) {
            if (!tableExists(db, table)) continue
            db.execSQL("DELETE FROM $table WHERE ts < ?", arrayOf(cutoff))
        }
        return changes(db) != before
    }

    private fun slimAgedHeartRate(db: SupportSQLiteDatabase, cutoff: Long) {
        if (!tableExists(db, "hrSample")) return
        db.execSQL("DROP TABLE IF EXISTS hr_aged_keep")
        db.execSQL(
            """
            CREATE TEMP TABLE hr_aged_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm INTEGER NOT NULL, synced INTEGER,
                PRIMARY KEY (deviceId, ts)
            )
            """.trimIndent(),
        )
        sampleWorkoutSeries(
            db, into = "hr_aged_keep", source = "hrSample",
            insertColumns = "deviceId, ts, bpm, synced", selectValues = "h.bpm, h.synced", cutoff = cutoff,
        )
        db.execSQL("DELETE FROM hrSample WHERE ts < ?", arrayOf(cutoff))
        db.execSQL(
            """
            INSERT INTO hrSample (deviceId, ts, bpm, synced)
            SELECT deviceId, ts, bpm, synced FROM hr_aged_keep
            """.trimIndent(),
        )
        db.execSQL("DROP TABLE hr_aged_keep")
    }

    private fun slimAgedPpgHeartRate(db: SupportSQLiteDatabase, cutoff: Long) {
        if (!tableExists(db, "ppgHrSample")) return
        db.execSQL("DROP TABLE IF EXISTS ppg_aged_keep")
        db.execSQL(
            """
            CREATE TEMP TABLE ppg_aged_keep (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm REAL NOT NULL, conf REAL,
                PRIMARY KEY (deviceId, ts)
            )
            """.trimIndent(),
        )
        sampleWorkoutSeries(
            db, into = "ppg_aged_keep", source = "ppgHrSample",
            insertColumns = "deviceId, ts, bpm, conf", selectValues = "h.bpm, h.conf", cutoff = cutoff,
        )
        db.execSQL("DELETE FROM ppgHrSample WHERE ts < ?", arrayOf(cutoff))
        db.execSQL(
            """
            INSERT INTO ppgHrSample (deviceId, ts, bpm, conf)
            SELECT deviceId, ts, bpm, conf FROM ppg_aged_keep
            """.trimIndent(),
        )
        db.execSQL("DROP TABLE ppg_aged_keep")
    }

    private fun sampleWorkoutSeries(
        db: SupportSQLiteDatabase,
        into: String,
        source: String,
        insertColumns: String,
        selectValues: String,
        cutoff: Long,
    ) {
        val spans = ArrayList<Triple<String, Long, Long>>()
        db.query(
            """
            SELECT deviceId, startTs, endTs FROM workout
            WHERE deviceId IS NOT NULL AND endTs >= startTs
              AND (endTs - startTs) <= ?
            """.trimIndent(),
            arrayOf(MAX_SAMPLED_WORKOUT_SECONDS),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                spans.add(Triple(cursor.getString(0), cursor.getLong(1), cursor.getLong(2)))
            }
        }
        for ((deviceId, startTs, endTs) in spans) {
            val first = ((startTs - 60) / SAMPLE_SECONDS) * SAMPLE_SECONDS
            val last = ((endTs + 60) / SAMPLE_SECONDS) * SAMPLE_SECONDS
            var slot = first
            while (slot <= last) {
                val chunkLast = minOf(last, slot + SAMPLE_SECONDS * (CHUNK_SLOTS - 1))
                db.execSQL(
                    """
                    INSERT OR IGNORE INTO $into ($insertColumns)
                    WITH RECURSIVE slot(ts) AS (
                        SELECT ? AS ts
                        UNION ALL
                        SELECT ts + $SAMPLE_SECONDS FROM slot
                        WHERE ts + $SAMPLE_SECONDS <= ?
                    )
                    SELECT ?, h.ts, $selectValues
                    FROM slot s
                    JOIN $source h ON h.deviceId = ? AND h.ts = (
                        SELECT MIN(h2.ts) FROM $source h2
                        WHERE h2.deviceId = ?
                          AND h2.ts >= s.ts AND h2.ts < s.ts + $SAMPLE_SECONDS
                          AND h2.ts < ?
                    )
                    """.trimIndent(),
                    arrayOf(slot, chunkLast, deviceId, deviceId, deviceId, cutoff),
                )
                slot = chunkLast + SAMPLE_SECONDS
            }
        }
    }

    private fun tableExists(db: SupportSQLiteDatabase, name: String): Boolean {
        db.query(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            arrayOf(name),
        ).use { cursor -> return cursor.moveToFirst() }
    }

    private fun changes(db: SupportSQLiteDatabase): Long {
        db.query("SELECT total_changes()").use { cursor ->
            return if (cursor.moveToFirst()) cursor.getLong(0) else 0L
        }
    }
}
