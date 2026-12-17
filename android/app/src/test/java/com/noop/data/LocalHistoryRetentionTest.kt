package com.noop.data

import android.database.sqlite.SQLiteDatabase
import androidx.sqlite.db.framework.FrameworkSQLiteDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class LocalHistoryRetentionTest {
    @Test
    fun agesOldHeartRateAndKeepsRecentSamples() {
        val raw = SQLiteDatabase.create(null)
        raw.execSQL(
            """
            CREATE TABLE hrSample (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, bpm INTEGER NOT NULL, synced INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (deviceId, ts)
            )
            """.trimIndent(),
        )
        raw.execSQL(
            """
            CREATE TABLE workout (
                deviceId TEXT NOT NULL, startTs INTEGER NOT NULL, endTs INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        raw.execSQL(
            """
            CREATE TABLE sleepSession (
                deviceId TEXT NOT NULL, startTs INTEGER NOT NULL, endTs INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        raw.execSQL(
            """
            CREATE TABLE rrInterval (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, rrMs INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        raw.execSQL(
            """
            CREATE TABLE spo2Sample (
                deviceId TEXT NOT NULL, ts INTEGER NOT NULL, red INTEGER NOT NULL, ir INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        raw.execSQL(
            """
            CREATE TABLE dailyMetric (
                deviceId TEXT NOT NULL, day TEXT NOT NULL, recovery REAL
            )
            """.trimIndent(),
        )
        val now = 20_000_000L
        val recent = now - 3_600
        val old = now - LocalHistoryRetention.HOT_WINDOW_SECONDS - 86_400
        raw.execSQL(
            "INSERT INTO workout (deviceId, startTs, endTs) VALUES ('my-whoop', ?, ?)",
            arrayOf(old, old + 90),
        )
        raw.execSQL(
            "INSERT INTO sleepSession (deviceId, startTs, endTs) VALUES ('my-whoop', ?, ?)",
            arrayOf(old - 5_000, old - 4_000),
        )
        raw.execSQL(
            "INSERT INTO dailyMetric (deviceId, day, recovery) VALUES ('my-whoop', '2020-01-01', 50)",
        )
        for (ts in longArrayOf(old - 100_000, old, old + 1, old + 40, recent, recent + 1)) {
            raw.execSQL(
                "INSERT INTO hrSample (deviceId, ts, bpm, synced) VALUES ('my-whoop', ?, 110, 1)",
                arrayOf(ts),
            )
        }
        raw.execSQL(
            "INSERT INTO rrInterval (deviceId, ts, rrMs) VALUES ('my-whoop', ?, 800), ('my-whoop', ?, 810), ('my-whoop', ?, 820)",
            arrayOf(old - 4_500, old - 100_000, recent),
        )
        raw.execSQL(
            "INSERT INTO spo2Sample (deviceId, ts, red, ir) VALUES ('my-whoop', ?, 1, 1), ('my-whoop', ?, 1, 1)",
            arrayOf(old, recent),
        )

        LocalHistoryRetention.apply(FrameworkSQLiteDatabase(raw), now)

        val heart = mutableListOf<Long>()
        raw.rawQuery("SELECT ts FROM hrSample ORDER BY ts", null).use { cursor ->
            while (cursor.moveToNext()) heart += cursor.getLong(0)
        }
        assertFalse(heart.contains(old - 100_000))
        assertTrue(heart.contains(recent))
        assertTrue(heart.contains(recent + 1))
        assertTrue(heart.count { it < recent } < 3)
        assertEquals(2, count(raw, "rrInterval"))
        assertEquals(1, count(raw, "spo2Sample"))
        assertEquals(50.0, scalar(raw, "SELECT recovery FROM dailyMetric"), 0.0)
    }

    private fun count(db: SQLiteDatabase, table: String): Int {
        db.rawQuery("SELECT COUNT(*) FROM $table", null).use { cursor ->
            cursor.moveToFirst()
            return cursor.getInt(0)
        }
    }

    private fun scalar(db: SQLiteDatabase, sql: String): Double {
        db.rawQuery(sql, null).use { cursor ->
            cursor.moveToFirst()
            return cursor.getDouble(0)
        }
    }
}
