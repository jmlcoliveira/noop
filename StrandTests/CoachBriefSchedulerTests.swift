import XCTest
@testable import Strand

/// Pure due / BG-date helpers for the morning coaching brief (no BLE, no BGTask integration).
final class CoachBriefSchedulerTests: XCTestCase {

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var c = DateComponents()
        c.year = year; c.month = month; c.day = day
        c.hour = hour; c.minute = minute; c.second = 0
        return calendar.date(from: c)!
    }

    func testFixedModeDueAfterChosenMinute() {
        let now = date(year: 2026, month: 3, day: 10, hour: 7, minute: 5)
        XCTAssertTrue(CoachBriefScheduler.isDue(
            mode: .fixed, now: now, timeMinutes: 7 * 60,
            wakeEndTs: nil, wakeOffsetMinutes: 20, lastRunDayKey: nil, calendar: calendar))
        XCTAssertFalse(CoachBriefScheduler.isDue(
            mode: .fixed, now: date(year: 2026, month: 3, day: 10, hour: 6, minute: 59),
            timeMinutes: 7 * 60, wakeEndTs: nil, wakeOffsetMinutes: 20,
            lastRunDayKey: nil, calendar: calendar))
    }

    func testFixedModeNotDueWhenAlreadyRanToday() {
        let now = date(year: 2026, month: 3, day: 10, hour: 9, minute: 0)
        XCTAssertFalse(CoachBriefScheduler.isDue(
            mode: .fixed, now: now, timeMinutes: 7 * 60,
            wakeEndTs: nil, wakeOffsetMinutes: 20,
            lastRunDayKey: "2026-03-10", calendar: calendar))
    }

    func testAfterWakeDueOnceOffsetPassesOnWakeDay() {
        let wake = date(year: 2026, month: 3, day: 10, hour: 6, minute: 30)
        let wakeTs = Int64(wake.timeIntervalSince1970)
        XCTAssertFalse(CoachBriefScheduler.isDue(
            mode: .afterWake, now: date(year: 2026, month: 3, day: 10, hour: 6, minute: 40),
            timeMinutes: 7 * 60, wakeEndTs: wakeTs, wakeOffsetMinutes: 20,
            lastRunDayKey: nil, calendar: calendar))
        XCTAssertTrue(CoachBriefScheduler.isDue(
            mode: .afterWake, now: date(year: 2026, month: 3, day: 10, hour: 6, minute: 50),
            timeMinutes: 7 * 60, wakeEndTs: wakeTs, wakeOffsetMinutes: 20,
            lastRunDayKey: nil, calendar: calendar))
    }

    func testAfterWakeNotDueWithoutWakeOrOnWrongDay() {
        XCTAssertFalse(CoachBriefScheduler.isDue(
            mode: .afterWake, now: date(year: 2026, month: 3, day: 10, hour: 9, minute: 0),
            timeMinutes: 7 * 60, wakeEndTs: nil, wakeOffsetMinutes: 20,
            lastRunDayKey: nil, calendar: calendar))
        let yesterdayWake = date(year: 2026, month: 3, day: 9, hour: 6, minute: 30)
        XCTAssertFalse(CoachBriefScheduler.isDue(
            mode: .afterWake, now: date(year: 2026, month: 3, day: 10, hour: 9, minute: 0),
            timeMinutes: 7 * 60, wakeEndTs: Int64(yesterdayWake.timeIntervalSince1970),
            wakeOffsetMinutes: 20, lastRunDayKey: nil, calendar: calendar))
    }

    func testBackgroundWakeUsesWakeOffsetWhenStillAhead() {
        let now = date(year: 2026, month: 3, day: 10, hour: 6, minute: 0)
        let wake = date(year: 2026, month: 3, day: 10, hour: 6, minute: 30)
        let delay = CoachBriefScheduler.secondsUntilBackgroundWake(
            mode: .afterWake, now: now, timeMinutes: 7 * 60,
            wakeEndTs: Int64(wake.timeIntervalSince1970), wakeOffsetMinutes: 20,
            calendar: calendar)
        // Due at 06:50 → 50 minutes from 06:00.
        XCTAssertEqual(delay, 50 * 60, accuracy: 1)
    }

    func testBackgroundWakeFallsBackToFixedWhenWakeMissing() {
        let now = date(year: 2026, month: 3, day: 10, hour: 6, minute: 0)
        let delay = CoachBriefScheduler.secondsUntilBackgroundWake(
            mode: .afterWake, now: now, timeMinutes: 7 * 60,
            wakeEndTs: nil, wakeOffsetMinutes: 20, calendar: calendar)
        let expected = CoachBriefScheduler.secondsToNextOccurrence(7 * 60, now: now, calendar: calendar)
        XCTAssertEqual(delay, expected, accuracy: 1)
    }

    @MainActor
    func testGenerationInFlightCoalescesSecondClaim() {
        XCTAssertTrue(CoachBriefScheduler.claimGenerationForTesting())
        XCTAssertFalse(CoachBriefScheduler.claimGenerationForTesting())
        CoachBriefScheduler.releaseGenerationForTesting()
        XCTAssertTrue(CoachBriefScheduler.claimGenerationForTesting())
        CoachBriefScheduler.releaseGenerationForTesting()
    }
}
