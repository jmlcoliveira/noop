import XCTest
import WhoopStore
@testable import Strand

/// Pins Home's Sleep & activity main/nap split to the same selector the Sleep tab uses, so an
/// afternoon nap can never replace the overnight main night (the LiquidToday `repo.sleeps.last` bug).
final class HomeSleepActivityResolutionTests: XCTestCase {

    private let midnight = 1_749_513_600

    private func session(start: Int, durationMin: Int, stages: String) -> CachedSleepSession {
        CachedSleepSession(startTs: start, endTs: start + durationMin * 60,
                           efficiency: nil, restingHr: nil, avgHrv: nil, stagesJSON: stages)
    }

    func testMainNightPlusLaterNapPicksMainAndLabelsNap() {
        let nightStart = midnight - 60 * 60 // 23:00
        let napStart = midnight + 14 * 60 * 60 // 14:00 next calendar day end still "today"
        let night = session(
            start: nightStart, durationMin: 416,
            stages: #"{"awake":24,"light":214,"deep":82,"rem":96}"#) // 392 asleep
        let nap = session(
            start: napStart, durationMin: 50,
            stages: #"{"awake":2,"light":30,"deep":10,"rem":8}"#) // 48 asleep

        // Sorted like SleepMerge / repo.sleeps: ascending startTs — nap is last.
        let sessions = [night, nap]
        let resolved = SleepView.resolveDaySleepActivities(sessions, fallbackMainAsleepMinutes: 392)

        XCTAssertEqual(resolved.mainSession?.startTs, night.startTs)
        XCTAssertEqual(resolved.mainSession?.endTs, night.endTs)
        XCTAssertEqual(resolved.mainAsleepMinutes ?? -1, 392, accuracy: 1e-9)
        XCTAssertEqual(resolved.napSessions.map(\.startTs), [nap.startTs])

        let rows = PulseDayActivityLogic.sleepRows(
            dayKey: "2025-06-10",
            mainSession: resolved.mainSession,
            mainAsleepMinutes: resolved.mainAsleepMinutes,
            napSessions: resolved.napSessions)
        XCTAssertEqual(rows.map(\.kind), [.sleep, .nap])
        XCTAssertEqual(rows.map(\.title), [
            String(localized: "Main sleep"),
            String(localized: "Nap"),
        ])
        XCTAssertEqual(rows[0].startTs, night.effectiveStartTs)
        XCTAssertEqual(rows[1].startTs, nap.effectiveStartTs)
        XCTAssertEqual(rows[1].durationMinutes ?? -1, 48, accuracy: 1e-9)
    }

    func testNapOnlyDayRemainsSleep() {
        let napStart = midnight + 14 * 60 * 60
        let nap = session(
            start: napStart, durationMin: 50,
            stages: #"{"awake":2,"light":30,"deep":10,"rem":8}"#)

        let resolved = SleepView.resolveDaySleepActivities([nap])
        XCTAssertEqual(resolved.mainSession?.startTs, nap.startTs)
        XCTAssertTrue(resolved.napSessions.isEmpty)
        XCTAssertEqual(resolved.mainAsleepMinutes ?? -1, 48, accuracy: 1e-9)

        let rows = PulseDayActivityLogic.sleepRows(
            dayKey: "2025-06-10",
            mainSession: resolved.mainSession,
            mainAsleepMinutes: resolved.mainAsleepMinutes,
            napSessions: resolved.napSessions)
        XCTAssertEqual(rows.map(\.kind), [.sleep])
        XCTAssertEqual(rows.first?.title, String(localized: "Sleep"))
    }

    func testBridgedBiphasicMainNightDoesNotListSiblingsAsNaps() {
        let firstStart = midnight - 60 * 60 // 23:00
        let secondStart = midnight + 90 * 60 // 01:30, 30-minute gap
        let napStart = midnight + 14 * 60 * 60
        let first = session(
            start: firstStart, durationMin: 120,
            stages: #"{"awake":10,"light":70,"deep":25,"rem":15}"#) // 110
        let second = session(
            start: secondStart, durationMin: 210,
            stages: #"{"awake":15,"light":120,"deep":40,"rem":35}"#) // 195
        let nap = session(
            start: napStart, durationMin: 50,
            stages: #"{"awake":2,"light":30,"deep":10,"rem":8}"#) // 48

        let resolved = SleepView.resolveDaySleepActivities([first, second, nap])
        XCTAssertEqual(resolved.napSessions.map(\.startTs), [nap.startTs])
        XCTAssertEqual(resolved.mainSession?.startTs, first.effectiveStartTs)
        XCTAssertEqual(resolved.mainSession?.endTs, second.endTs)
        XCTAssertEqual(resolved.mainAsleepMinutes ?? -1, 305, accuracy: 1e-9)

        let rows = PulseDayActivityLogic.sleepRows(
            dayKey: "2025-06-10",
            mainSession: resolved.mainSession,
            mainAsleepMinutes: resolved.mainAsleepMinutes,
            napSessions: resolved.napSessions)
        XCTAssertEqual(rows.map(\.kind), [.sleep, .nap])
        XCTAssertEqual(rows.map(\.title), [
            String(localized: "Main sleep"),
            String(localized: "Nap"),
        ])
    }

    func testFallbackMainMinutesWhenStagesMissing() {
        let night = CachedSleepSession(
            startTs: midnight - 60 * 60,
            endTs: midnight + 7 * 60 * 60,
            efficiency: nil, restingHr: nil, avgHrv: nil, stagesJSON: nil)
        let resolved = SleepView.resolveDaySleepActivities(
            [night], fallbackMainAsleepMinutes: 401)
        XCTAssertEqual(resolved.mainAsleepMinutes ?? -1, 401, accuracy: 1e-9)
    }
}
