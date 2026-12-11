import Foundation
import UserNotifications
#if os(iOS)
import BackgroundTasks
import WidgetKit
#endif

/// PRD-K5: a user-scheduled, LOCAL notification that delivers a one-line morning coaching brief,
/// generated on-device via the user's already-configured Coach provider, at a chosen time each day.
/// Tap → opens Coach with the full brief. No push server, no cloud — the network call is the SAME
/// bring-your-own-key request Coach already makes on every send, just user-armed on a daily timer
/// instead of triggered by a tap. Default OFF, like every NOOP automation.
///
/// Cross-platform (macOS + iOS), same architecture as `ScheduledDebugExport`:
/// - **macOS** — the app is usually running; a foreground `DispatchSourceTimer` fires at the chosen
///   minute, and `catchUpIfDue` covers the time having passed while the app wasn't open.
/// - **iOS** — a sideloaded, backgrounded app can't guarantee a wake at the exact minute. A
///   `BGAppRefreshTaskRequest` is submitted for *no earlier than* the chosen time; iOS decides when it
///   actually runs. If the slot is missed entirely (app never woken), the next foreground open's
///   `activateIfEnabled` catches up and generates then instead — same honest "best-effort" posture
///   `ScheduledDebugExport`'s Settings copy already uses. Post-offload / deferred-rescore hooks also
///   call catch-up so a background strap sync can deliver without opening the Coach tab.
///
/// Triple-gated network call: `enabled` (this feature, default OFF) + a saved Coach key + the existing
/// `dataConsent`. `generateBrief` is `AICoachEngine.generateBrief()`, itself gated on both of those; this
/// scheduler additionally never marks a day "done" on a failed generation, so a missing key/consent (or
/// a transient network failure) simply retries next wake rather than going permanently silent.
@MainActor
enum CoachBriefScheduler {

    // MARK: - Persisted settings (own keys; mirrors ScheduledDebugExport's shape)

    private enum K {
        static let enabled = "coachBrief.enabled"          // master enable; default OFF
        static let time = "coachBrief.timeMinutes"         // minutes since local midnight; default 07:00
        static let scheduleMode = "coachBrief.scheduleMode" // fixed | afterWake; default fixed
        static let wakeOffset = "coachBrief.wakeOffsetMinutes" // minutes after wake; default 20
        static let wakeAnchor = "coachBrief.wakeAnchorEndTs" // last endTs used to arm today's slot
        static let lastRun = "coachBrief.lastRunDayKey"    // yyyy-MM-dd of the last GENERATED brief (dedup)
        static let lastRunSource = "coachBrief.lastRunSource"
        static let storedBrief = "coachBrief.storedText"   // the full brief, for the notification tap-through
        static let hasUnconsumed = "coachBrief.hasUnconsumedBrief"
        // K10: the brief text mirrored into the App Group so the widget extension (separate process)
        // can read it. The app's own UserDefaults.standard isn't visible to the widget.
        static let widgetBriefKey = "coachBrief.widgetText"
        static let widgetBriefDateKey = "coachBrief.widgetDate"
    }

    /// How the daily brief is scheduled.
    enum ScheduleMode: String, CaseIterable, Identifiable {
        case fixed
        case afterWake
        var id: String { rawValue }
    }

    /// Which entry point last successfully delivered (or last attempted, for generateNow).
    enum RunSource: String {
        case bgTask
        case foreground
        case postOffload
        case postRescore
        case generateNow
    }

    /// 07:00 — a brief waiting when you check your phone (matches `ScheduledDebugExport`'s default).
    static let defaultTimeMinutes = 7 * 60
    /// Default delay after scored wake for `.afterWake` mode (not a user-facing slider in v1).
    static let defaultWakeOffsetMinutes = 20
    private static let minutesPerDay = 24 * 60

    /// Category id the posted notification carries, so `NotificationPresenter` can recognise a brief tap
    /// (as opposed to any other local notification) and route it to Coach.
    static let notificationCategoryId = "coach-brief"
    private static let requestIdPrefix = "coach-brief-"

    /// Optional wake-end resolver injected by the iOS app layer (active strap → primary sleep endTs).
    /// Nil on macOS / in tests unless set. Used for `.afterWake` due checks and BG earliestBeginDate.
    static var resolvePrimaryWakeEndTs: (() async -> Int64?)?

    /// The Coach master switch, under the same `noop.` key Android writes and `RootTabView` binds.
    ///
    /// Read through `object(forKey:)` rather than `bool(forKey:)` because this pref defaults to TRUE and
    /// `bool(forKey:)` answers FALSE for a key that was never written. Taking the shorter spelling here
    /// would have disabled the Coach for every install that had never opened the toggle, which is exactly
    /// the population whose behaviour must not change.
    static var coachMasterEnabled: Bool {
        guard UserDefaults.standard.object(forKey: "noop.coachEnabled") != nil else { return true }
        return UserDefaults.standard.bool(forKey: "noop.coachEnabled")
    }

    /// Tear down whatever the brief has left lying around when the Coach master switch goes off.
    ///
    /// Gating `isEnabled` alone stops the NEXT brief being generated, which is the network half, but it
    /// leaves the LAST one on the wearer's home screen: the widget renders whatever was last published,
    /// so AI output would go on being displayed after the AI was switched off. Mirrors what
    /// `setEnabled(false)` already does for the brief's own flag, and what Android's `reschedule` does
    /// when it sees the master switch is off.
    ///
    /// Deliberately one-directional. Re-arming is not done here because this type is armed by
    /// `activateIfEnabled`, which `CoachView` calls when it appears -- a route that is reachable again the
    /// moment the switch goes back on, since the tab returns with it. Android re-arms on the flip instead,
    /// because there the brief is armed from app start rather than from the Coach screen.
    static func applyMasterSwitch(_ on: Bool) {
        guard !on else { return }
        cancel()
        // A brief already DELIVERED sits in Notification Centre until the wearer clears it, and tapping it
        // routes to Coach. Same leak as the widget, one surface over: AI output still on display, and in
        // this case still interactive, after the AI was switched off. Pending requests go too, so nothing
        // already queued can arrive afterwards.
        let centre = UNUserNotificationCenter.current()
        centre.getDeliveredNotifications { delivered in
            let ids = delivered.map(\.request.identifier).filter { $0.hasPrefix(requestIdPrefix) }
            guard !ids.isEmpty else { return }
            centre.removeDeliveredNotifications(withIdentifiers: ids)
        }
        centre.getPendingNotificationRequests { pending in
            let ids = pending.map(\.identifier).filter { $0.hasPrefix(requestIdPrefix) }
            guard !ids.isEmpty else { return }
            centre.removePendingNotificationRequests(withIdentifiers: ids)
        }
        #if os(iOS)
        publishToWidget(nil)
        #endif
    }

    /// Whether the daily brief should run. Both gates, so the brief's own default-off flag keeps its
    /// meaning while the master switch can veto it outright.
    static var isEnabled: Bool { coachMasterEnabled && UserDefaults.standard.bool(forKey: K.enabled) }

    /// Time-of-day to generate, minutes since local midnight. Clamped to a valid minute. Default 07:00.
    /// In `.afterWake` mode this remains the BG backstop when wake is unknown.
    static var timeMinutes: Int {
        let v = UserDefaults.standard.object(forKey: K.time) as? Int ?? defaultTimeMinutes
        return min(max(v, 0), minutesPerDay - 1)
    }

    /// Fixed wall-clock vs after scored wake. Default `.fixed` preserves behaviour for existing installs.
    static var scheduleMode: ScheduleMode {
        let raw = UserDefaults.standard.string(forKey: K.scheduleMode) ?? ScheduleMode.fixed.rawValue
        return ScheduleMode(rawValue: raw) ?? .fixed
    }

    /// Minutes after primary-sleep `endTs` before the brief is due in `.afterWake` mode.
    static var wakeOffsetMinutes: Int {
        let v = UserDefaults.standard.object(forKey: K.wakeOffset) as? Int ?? defaultWakeOffsetMinutes
        return min(max(v, 0), minutesPerDay - 1)
    }

    /// Last primary-sleep `endTs` used to arm today's after-wake slot (dedup / avoid thrashing BG submit).
    static var wakeAnchorEndTs: Int64? {
        guard UserDefaults.standard.object(forKey: K.wakeAnchor) != nil else { return nil }
        return Int64(UserDefaults.standard.integer(forKey: K.wakeAnchor))
    }

    /// The most recently generated full brief text (for the notification tap-through), or nil before the
    /// first successful generation.
    static var storedBrief: String? { UserDefaults.standard.string(forKey: K.storedBrief) }

    /// True when a generated brief hasn't yet been surfaced in the Coach transcript. Set right after a
    /// successful generation; cleared by `consumeStoredBrief()`.
    static var hasUnconsumedBrief: Bool { UserDefaults.standard.bool(forKey: K.hasUnconsumed) }

    /// Last successful delivery / generateNow source, for diagnostics.
    static var lastRunSource: String? { UserDefaults.standard.string(forKey: K.lastRunSource) }

    /// Coach reads this once (on appear, with an empty transcript) to surface the stored brief as its
    /// first message without re-generating or re-sending anything. Returns nil (and leaves state
    /// untouched) when there's nothing unconsumed, so a normal open is unaffected.
    static func consumeStoredBrief() -> String? {
        guard hasUnconsumedBrief, let text = storedBrief else { return nil }
        UserDefaults.standard.set(false, forKey: K.hasUnconsumed)
        return text
    }

    // MARK: - K10: Widget-facing API (App Group, iOS only)

    #if os(iOS)
    /// Publish (or clear) the brief into the App Group so the widget extension can read it. Called
    /// from `catchUpIfDue` / `generateNow` after a successful generation, and from `setEnabled(false)`
    /// to clear the widget when the user turns the feature off.
    static func publishToWidget(_ text: String?) {
        guard let defaults = UserDefaults(suiteName: WidgetSnapshot.suiteName) else { return }
        if let text {
            defaults.set(text, forKey: K.widgetBriefKey)
            defaults.set(Date(), forKey: K.widgetBriefDateKey)
        } else {
            defaults.removeObject(forKey: K.widgetBriefKey)
            defaults.removeObject(forKey: K.widgetBriefDateKey)
        }
        // Nudge WidgetKit to reload the coach-brief widget's timeline so it picks up the new text
        // without waiting for the next scheduled refresh. The kind string must match the widget's
        // `kind` property (see CoachBriefWidget.swift in StrandiOSWidgets).
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }
    #endif

    /// The WidgetKit kind string for the coach-brief widget. Must match the `kind` property on
    /// `CoachBriefWidget` in `StrandiOSWidgets/`. Declared here so `publishToWidget` can reload
    /// timelines without importing the widget extension's type (the app target can't see it).
    static let widgetKind = "CoachBriefWidget"

    // MARK: - Enable / configure (Settings calls these)

    /// The result of enabling the schedule — mirrors `WindDownNudge.EnableOutcome` so the UI can revert
    /// the toggle and point at Settings on denial instead of persisting a dead "on" state.
    enum EnableOutcome { case scheduled, denied, off }

    /// Enable/disable and (re)schedule. Enabling gates on notification authorization first (asks once if
    /// undetermined; reports `.denied` rather than silently scheduling something the OS will never
    /// deliver). `completion` always runs on the main actor.
    static func setEnabled(_ on: Bool,
                            generateBrief: @escaping () async -> String?,
                            completion: (@MainActor (EnableOutcome) -> Void)? = nil) {
        guard on else {
            UserDefaults.standard.set(false, forKey: K.enabled)
            cancel()
            #if os(iOS)
            publishToWidget(nil)  // K10: clear the widget when the feature is turned off
            #endif
            completion?(.off)
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            Task { @MainActor in
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    UserDefaults.standard.set(true, forKey: K.enabled)
                    scheduleNext(generateBrief: generateBrief)
                    completion?(.scheduled)
                case .notDetermined:
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                        Task { @MainActor in
                            if granted {
                                UserDefaults.standard.set(true, forKey: K.enabled)
                                scheduleNext(generateBrief: generateBrief)
                                completion?(.scheduled)
                            } else {
                                UserDefaults.standard.set(false, forKey: K.enabled)
                                completion?(.denied)
                            }
                        }
                    }
                default:
                    UserDefaults.standard.set(false, forKey: K.enabled)
                    completion?(.denied)
                }
            }
        }
    }

    /// Update the time-of-day and reschedule so the new time takes effect immediately.
    static func setTimeMinutes(_ minutes: Int, generateBrief: @escaping () async -> String?) {
        UserDefaults.standard.set(min(max(minutes, 0), minutesPerDay - 1), forKey: K.time)
        if isEnabled { scheduleNext(generateBrief: generateBrief) }
    }

    /// Switch between fixed time and after-wake; reschedule when enabled.
    static func setScheduleMode(_ mode: ScheduleMode, generateBrief: @escaping () async -> String?) {
        UserDefaults.standard.set(mode.rawValue, forKey: K.scheduleMode)
        if isEnabled { scheduleNext(generateBrief: generateBrief) }
    }

    /// Call whenever Coach (or its settings) appears so the schedule self-heals (re-arms the macOS timer
    /// after a relaunch, re-submits the iOS request) and a slot missed while the app wasn't open still
    /// generates once. No-op when the feature is off.
    static func activateIfEnabled(generateBrief: @escaping () async -> String?) {
        guard isEnabled else { return }
        scheduleNext(generateBrief: generateBrief)
        Task { await catchUpIfDue(source: .foreground, generateBrief: generateBrief) }
    }

    /// The explicit "Generate now" button: always generates and stores, ignoring the once-per-day dedup,
    /// so a tap produces a fresh brief there and then. Does NOT post a notification (the user is already
    /// looking at Coach) and does NOT touch `lastRun`, so today's scheduled slot still fires normally.
    /// Returns the brief text, or nil on failure (no key/consent/network) — the caller surfaces that.
    @discardableResult
    static func generateNow(generateBrief: () async -> String?) async -> String? {
        recordRunSource(.generateNow)
        return await generateBrief()
    }

    // MARK: - Due check + generation

    /// Whether a generation attempt is already running, so only one can be in flight at a time.
    ///
    /// `lastRun` is written only AFTER a successful generation, deliberately, so a failure retries at the
    /// next wake rather than marking the day done. That leaves the day guard open across a suspension:
    /// a caller reads `lastRun`, `await generateBrief()` suspends, and a second caller reaching the same
    /// guard still sees yesterday's value. Two call sites now arm the schedule (Coach's own `.task` and
    /// the scene-phase entry), so a cold launch straight onto the Coach tab could run two generations at
    /// once, paying for two provider calls and posting two brief notifications for the same day.
    ///
    /// Claiming is what makes the day guard hold across that await. MainActor-isolated because the two
    /// callers arrive on different executors: `activateIfEnabled` starts an unstructured `Task` with no
    /// isolation, while the BGTask handler runs its worker on the MainActor.
    @MainActor private static var generationInFlight = false

    /// Take the single generation slot, or report that another attempt already holds it.
    @MainActor static func claimGenerationForTesting() -> Bool { claimGeneration() }

    @MainActor private static func claimGeneration() -> Bool {
        guard !generationInFlight else { return false }
        generationInFlight = true
        return true
    }

    /// Give the generation slot back. Always called immediately after the attempt, before either outcome
    /// is branched on, so a failed generation releases it exactly like a successful one.
    @MainActor static func releaseGenerationForTesting() { releaseGeneration() }

    @MainActor private static func releaseGeneration() { generationInFlight = false }

    /// Pure due predicate for fixed and after-wake modes. Unit-testable without UserDefaults / BGTask.
    static func isDue(mode: ScheduleMode,
                      now: Date,
                      timeMinutes: Int,
                      wakeEndTs: Int64?,
                      wakeOffsetMinutes: Int,
                      lastRunDayKey: String?,
                      calendar: Calendar = .current) -> Bool {
        let today = dayKey(now, calendar: calendar)
        guard lastRunDayKey != today else { return false }
        switch mode {
        case .fixed:
            let comps = calendar.dateComponents([.hour, .minute], from: now)
            let nowMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            return nowMinutes >= timeMinutes
        case .afterWake:
            guard let wakeEndTs else { return false }
            let wake = Date(timeIntervalSince1970: TimeInterval(wakeEndTs))
            guard calendar.isDate(wake, inSameDayAs: now) else { return false }
            let dueAt = wake.addingTimeInterval(TimeInterval(wakeOffsetMinutes * 60))
            return now >= dueAt
        }
    }

    /// Seconds until the next BG earliestBeginDate candidate. After-wake uses wake+offset when that is
    /// still ahead today; otherwise falls back to the next fixed `timeMinutes` as a backstop so a missing
    /// wake does not silence the brief forever.
    static func secondsUntilBackgroundWake(mode: ScheduleMode,
                                           now: Date = Date(),
                                           timeMinutes: Int,
                                           wakeEndTs: Int64?,
                                           wakeOffsetMinutes: Int,
                                           calendar: Calendar = .current) -> TimeInterval {
        switch mode {
        case .fixed:
            return secondsToNextOccurrence(timeMinutes, now: now, calendar: calendar)
        case .afterWake:
            if let wakeEndTs {
                let wake = Date(timeIntervalSince1970: TimeInterval(wakeEndTs))
                if calendar.isDate(wake, inSameDayAs: now) {
                    let dueAt = wake.addingTimeInterval(TimeInterval(wakeOffsetMinutes * 60))
                    if dueAt > now {
                        return max(1, dueAt.timeIntervalSince(now))
                    }
                }
            }
            return secondsToNextOccurrence(timeMinutes, now: now, calendar: calendar)
        }
    }

    /// If today's brief is due and hasn't generated today, generate it once: store the text, mark today
    /// done, and post the notification. Covers macOS launches, iOS foreground/BGTask paths, and the
    /// post-offload / deferred-rescore hooks.
    ///
    /// Returns whether this call can be considered successful: `true` when there was nothing to do
    /// (feature off, not yet time, or already ran today) or generation succeeded; `false` only when
    /// generation was attempted and failed (so the iOS BGTask handler can report the real outcome and
    /// retry on the next wake instead of marking the day done on a failure).
    @discardableResult
    static func catchUpIfDue(source: RunSource = .foreground,
                             generateBrief: () async -> String?) async -> Bool {
        guard isEnabled else { return true }
        let now = Date()
        let wakeEndTs = await resolvePrimaryWakeEndTs?()
        noteWakeEndTsIfAdvanced(wakeEndTs)
        let due = isDue(mode: scheduleMode,
                        now: now,
                        timeMinutes: timeMinutes,
                        wakeEndTs: wakeEndTs,
                        wakeOffsetMinutes: wakeOffsetMinutes,
                        lastRunDayKey: UserDefaults.standard.string(forKey: K.lastRun))
        guard due else { return true }

        // One attempt at a time; see `generationInFlight` for why the day guard alone is not enough.
        guard await claimGeneration() else { return true }
        let generated = await generateBrief()
        await releaseGeneration()

        guard let text = generated else {
            // No key/consent/network, or the provider returned nothing. Never mark the day done, so the
            // next wake (BGTask retry, or the next foreground open) tries again. Post a low-key retry
            // notification rather than silently doing nothing — the PRD's "unavailable, tap to retry".
            liveLogFailure(source: source, mode: scheduleMode)
            postNotification(title: String(localized: "Coach brief unavailable"),
                              body: String(localized: "Couldn't generate today's brief. Tap to try again in Coach."),
                              isRetry: true)
            return false
        }

        UserDefaults.standard.set(dayKey(now), forKey: K.lastRun)
        UserDefaults.standard.set(text, forKey: K.storedBrief)
        UserDefaults.standard.set(true, forKey: K.hasUnconsumed)
        recordRunSource(source)
        #if os(iOS)
        publishToWidget(text)  // K10: mirror into the App Group for the widget
        #endif
        postNotification(title: String(localized: "Today's coaching brief"),
                          body: oneLineSummary(from: text))
        return true
    }

    /// Re-arm after a newly scored wake appears or advances (post-offload / rescore). Cheap when the
    /// feature is off or the endTs did not move.
    static func noteWakeAndRescheduleIfNeeded(wakeEndTs: Int64?,
                                              generateBrief: @escaping () async -> String?) {
        guard isEnabled else { return }
        guard noteWakeEndTsIfAdvanced(wakeEndTs) else { return }
        scheduleNext(generateBrief: generateBrief)
    }

    /// Pure: the notification body is the brief's first non-empty line, trimmed and length-capped so it
    /// fits a notification banner. Unit-testable without any I/O.
    static func oneLineSummary(from brief: String, maxLength: Int = 120) -> String {
        let firstLine = brief
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? brief
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        let cut = trimmed.index(trimmed.startIndex, offsetBy: maxLength)
        return trimmed[..<cut].trimmingCharacters(in: .whitespaces) + "…"
    }

    @discardableResult
    private static func noteWakeEndTsIfAdvanced(_ wakeEndTs: Int64?) -> Bool {
        guard let wakeEndTs else { return false }
        if let previous = Self.wakeAnchorEndTs, previous >= wakeEndTs { return false }
        UserDefaults.standard.set(Int(wakeEndTs), forKey: K.wakeAnchor)
        return true
    }

    private static func recordRunSource(_ source: RunSource) {
        UserDefaults.standard.set(source.rawValue, forKey: K.lastRunSource)
    }

    private static func liveLogFailure(source: RunSource, mode: ScheduleMode) {
        logBackgroundFailure?(
            "coach brief: generation failed (source=\(source.rawValue) mode=\(mode.rawValue))"
        )
    }

    private static func postNotification(title: String, body: String, isRetry: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = notificationCategoryId
        // Immediate delivery (trigger nil) — this fires the moment generation completes, it is not a
        // pre-scheduled fixed-content trigger like `WindDownNudge`'s. One id per day, so a retry
        // replaces rather than stacks the earlier attempt's notification.
        let request = UNNotificationRequest(identifier: requestIdPrefix + dayKey(Date()),
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// yyyy-MM-dd local-day key for the once-per-day dedup. POSIX locale so the key is stable everywhere.
    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Seconds from now until the next wall-clock occurrence of `minuteOfDay` (today if still ahead, else
    /// tomorrow). Mirrors `ScheduledDebugExport.secondsToNextOccurrence`.
    static func secondsToNextOccurrence(_ minuteOfDay: Int, now: Date = Date(),
                                        calendar: Calendar = .current) -> TimeInterval {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = minuteOfDay / 60
        comps.minute = minuteOfDay % 60
        comps.second = 0
        var target = calendar.date(from: comps) ?? now
        if target <= now { target = calendar.date(byAdding: .day, value: 1, to: target) ?? target }
        return max(1, target.timeIntervalSince(now))
    }

    // MARK: - Scheduling

    private static var macTimer: DispatchSourceTimer?

    /// (Re)arm the next occurrence. macOS uses a foreground `DispatchSourceTimer`; iOS submits a
    /// background-refresh request. Both target the next due instant for the active schedule mode.
    private static func scheduleNext(generateBrief: @escaping () async -> String?) {
        #if os(macOS)
        macTimer?.cancel()
        macTimer = nil
        Task { @MainActor in
            let wake = await resolvePrimaryWakeEndTs?()
            let delay = secondsUntilBackgroundWake(mode: scheduleMode, timeMinutes: timeMinutes,
                                                   wakeEndTs: wake, wakeOffsetMinutes: wakeOffsetMinutes)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + delay)
            timer.setEventHandler {
                Task { @MainActor in
                    guard isEnabled else { return }
                    _ = await catchUpIfDue(source: .foreground, generateBrief: generateBrief)
                    scheduleNext(generateBrief: generateBrief)
                }
            }
            timer.resume()
            macTimer = timer
        }
        #elseif os(iOS)
        Task { await submitBackgroundRequest() }
        #endif
    }

    /// Cancel any armed schedule.
    private static func cancel() {
        #if os(macOS)
        macTimer?.cancel()
        macTimer = nil
        #elseif os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: bgTaskIdentifier)
        #endif
    }

    // MARK: - iOS background task plumbing

    #if os(iOS)
    /// iOS BGTask identifier, derived from the running bundle id so it tracks `BUNDLE_ID_PREFIX` and
    /// matches the iOS target's `BGTaskSchedulerPermittedIdentifiers` (Info.plist / project.yml).
    static let bgTaskIdentifier = BackgroundTaskIdentifier.identifier("coachbrief")
    private static var logBackgroundFailure: ((String) -> Void)?

    /// Register the BGTask handler. MUST be called from the app's launch (before launch finishes) — call
    /// this from `StrandiOSApp.init()` with the app-owned Coach and strap log.
    static func register(generateBrief: @escaping () async -> String?, log: @escaping (String) -> Void) {
        logBackgroundFailure = log
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgTaskIdentifier, using: nil) { task in
            let completion = TaskCompletionGuard(task: task)
            let worker = Task { @MainActor in
                task.expirationHandler = { completion.finish(success: false) }
                guard isEnabled else {
                    completion.finish(success: true)
                    return
                }
                let succeeded = await catchUpIfDue(source: .bgTask, generateBrief: generateBrief)
                // Single-shot; request the next occurrence regardless of this run's outcome so a failed
                // generation still retries at the next wake rather than going silent for good.
                await submitBackgroundRequest()
                completion.finish(success: succeeded)
            }
            task.expirationHandler = { worker.cancel(); completion.finish(success: false) }
        }
    }

    /// `BGTask` completion is single-shot even when the normal path races expiration.
    private final class TaskCompletionGuard: @unchecked Sendable {
        private let task: BGTask
        private let lock = NSLock()
        private var finished = false

        init(task: BGTask) { self.task = task }

        func finish(success: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: success)
            task.expirationHandler = nil
        }
    }

    /// Submit a background-refresh request for *no earlier than* the next due instant. iOS decides when
    /// (and whether) to actually run it — best-effort, same honesty as `ScheduledDebugExport`.
    private static func submitBackgroundRequest() async {
        let wake = await resolvePrimaryWakeEndTs?()
        noteWakeEndTsIfAdvanced(wake)
        let request = BGAppRefreshTaskRequest(identifier: bgTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: secondsUntilBackgroundWake(
            mode: scheduleMode, timeMinutes: timeMinutes, wakeEndTs: wake,
            wakeOffsetMinutes: wakeOffsetMinutes))
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logBackgroundFailure?("coach brief: background request refused (\(error.localizedDescription))")
        }
    }
    #else
    private static var logBackgroundFailure: ((String) -> Void)?
    #endif
}
