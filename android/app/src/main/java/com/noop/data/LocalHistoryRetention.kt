package com.noop.data

import android.content.Context
import androidx.sqlite.db.SupportSQLiteDatabase

/**
 * Twin of Swift `LocalHistoryRetention`. Keeps 90 days of per-second samples, collapses older
 * heart rate to workout buckets, keeps older RR only inside sleep, and drops the other aged
 * per-second streams. Scores, sleep, workouts, and daily series stay.
 */
object LocalHistoryRetention {
    const val HOT_WINDOW_SECONDS = 90 * 24 * 60 * 60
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
            CREATE TEMP TABLE hr_aged_keep AS
            SELECT b.deviceId AS deviceId, b.ts AS ts, b.bpm AS bpm, src.synced AS synced
            FROM (
                SELECT s.deviceId AS deviceId,
                       (s.ts / 30) AS bucket,
                       MIN(s.ts) AS ts,
                       CAST(ROUND(AVG(CAST(s.bpm AS REAL))) AS INTEGER) AS bpm
                FROM (
                    SELECT DISTINCT h.deviceId AS deviceId, h.ts AS ts, h.bpm AS bpm
                    FROM workout w
                    JOIN hrSample h
                      ON h.deviceId = w.deviceId
                     AND h.ts BETWEEN (w.startTs - 60) AND (w.endTs + 60)
                    WHERE 1 = 1
                    AND h.ts < ?
                ) s
                GROUP BY s.deviceId, (s.ts / 30)
            ) b
            JOIN hrSample src ON src.deviceId = b.deviceId AND src.ts = b.ts
            """.trimIndent(),
            arrayOf(cutoff),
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
            CREATE TEMP TABLE ppg_aged_keep AS
            SELECT s.deviceId AS deviceId,
                   MIN(s.ts) AS ts,
                   AVG(s.bpm) AS bpm,
                   AVG(s.conf) AS conf
            FROM (
                SELECT DISTINCT h.deviceId AS deviceId, h.ts AS ts, h.bpm AS bpm, h.conf AS conf
                FROM workout w
                JOIN ppgHrSample h
                  ON h.deviceId = w.deviceId
                 AND h.ts BETWEEN (w.startTs - 60) AND (w.endTs + 60)
                WHERE 1 = 1
                AND h.ts < ?
            ) s
            GROUP BY s.deviceId, (s.ts / 30)
            """.trimIndent(),
            arrayOf(cutoff),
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
