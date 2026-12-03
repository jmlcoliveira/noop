# Pulse reliability and performance audit — 14 November 2026

This audit reviews the iPhone fork at `1f261464`. It follows reports of phone-wide lag,
connected-without-heart-rate behavior, delayed manual-workout Effort, a stair-machine workout
exported as Other, and a low lifting score. Three focused code reviews covered Bluetooth/HR,
sustained performance, and workouts/HealthKit. No product code, phone settings, or stored records
were changed during the investigation phase; the checkpoint below records the subsequent candidate.

A copy of the local store passed SQLite `quick_check`. Existing strap logs and preferences were
inspected read-only; personal workout records and raw diagnostic files remain in ignored `build/`
paths. The initial wireless Time Profiler recording ended after 1.561 seconds when the connection
dropped. A subsequent USB recording completed successfully; its limited baseline is below.

## USB Home baseline

After the owner connected the iPhone by USB, Time Profiler captured 31.335877 seconds on the same
iPhone 15 Pro Max running iOS 27.2. Home was visible before and after recording, at the same scroll
position; the app process remained unchanged. No app restart, installation, setting change, or
manual interaction was performed by the agent.

| Measurement | Observed result |
| --- | --- |
| Pulse sampled CPU weight, all threads | 0.844 seconds; approximately 2.7% of one core across the interval |
| Pulse sampled main-thread weight | 0.826 seconds |
| Detected stalls above 250 ms | None |
| Device thermal state | Fair throughout |
| Debug binary identity | Trace UUID matched the locally cached phone build |

The CPU bucket table independently integrates to the same 0.844 CPU-second equivalent as the
844 Pulse time-profile samples. Statistical sample weights are not exact method durations. This
short Debug-build recording included device mirroring/profiling; the agent did not restart the app
or attach an Xcode debugger.
It did not reproduce scrolling, a long workout, a reconnect failure, or a heavy analytics burst;
it establishes that stationary Home was inexpensive during this interval, not that intermittent
lag or energy drain is resolved. A post-fix comparison needs the same build configuration and an
interaction sequence that exercises the affected work.

## Findings and implementation order

### 1. Repair the disconnect recovery ordering

**Confirmed code defect; incident logs corroborate the sequence.**

`BLEManager.didDisconnectPeripheral` trips the bond-loop pause and immediately calls
`standingConnectWhilePausedIfDue(justTripped: true)` before clearing `state.connected`.
`shouldStandingConnectWhilePaused` requires the connection to be down, so the first request is
rejected. After teardown, the second call uses the newly recorded pause time and fails the
10-minute floor. The background standing connect that should recover this state is never parked.

The retained log shows repeated connection timeouts, a paused reconnect, and no corresponding
standing-connect message. The local store also contains an extended HR gap. The cause of the
original radio timeouts is still unknown; an acknowledged handshake is not evidence of a pairing
refusal.

**Change:** preserve a newly-tripped flag through teardown and issue one standing-connect request
only after the link is marked down and teardown is complete. Keep intentional-disconnect handling,
retry spacing, and the existing handshake intact. Describe observed timeouts in diagnostics rather
than asserting an unobserved cause.

**Verification:** cover a connected → timeout → newly paused → disconnected transition, one initial
parked request, the retry floor, intentional disconnect, and successful recovery without opening
the app. The existing pure gate test does not exercise delegate ordering. Physical strap validation
is needed after simulator/build checks and approval of the candidate phone build.

Code: `Strand/BLE/BLEManager.swift` — `shouldStandingConnectWhilePaused`,
`standingConnectWhilePausedIfDue`, `didDisconnectPeripheral`;
`StrandTests/BondLoopHardeningTests.swift`.

### 2. Bound background rescoring and workout capture work

**Recurring background work is present; phone-wide lag still needs a controlled profile.**

**Confirmed scheduler bypass.** Completed backfills can run analytics through
`RescoreBackgroundScheduler`. The ordinary offload policy spaces background passes, but explicitly
bypasses that spacing while a pass is already in progress. That call sets the engine's
`pendingForcedRescore`. On completion, the engine starts a bare `analyzeRecent(force: true)` task,
outside the scheduler and without the original `skipIfUnchanged` argument. Further backfills can
repeat this chain. Coalescing once per running pass does not bound an extended chain of passes.

Retained logs contain 43 completed cost records, including 32 marked backgrounded. They account
for 2,303.7 process-CPU seconds during those background-marked passes. One consecutive three-pass
sequence used 133.9 process-CPU seconds over 291.2 elapsed seconds, with queued backfills between
completions. These are process-wide counters, including BLE and other work during each pass, not
scorer-only measurements; they are also not a controlled estimate of battery impact. They establish
that the bypass is exercised, and make it a higher-priority target than hypothetical redraw costs.

During an active manual workout, every new sampled second also re-sums the entire workout,
fingerprints and rescans it for strain, publishes the updated workout, and synchronously encodes
and writes the growing sample snapshot to UserDefaults. This grows with session length and operates
independently of the visible screen. It is not a cause while no manual workout is active.

**Change:** retain each queued request's reason, scope, input generation, and fingerprint policy;
route every follow-up through the scheduler, coalesce debt against the latest generation, and honor
background budgets. Preserve explicitly forced edits, interruption recovery, and eventual scoring
of genuinely new data. Avoid redoing unchanged historical windows. Maintain a running workout sum and
count; calculate strain incrementally or on a bounded background cadence. Checkpoint workout
persistence on a bounded cadence and force it at pause, background, recovery, and end, with an
explicit durability guarantee.

**Verification:** record cooled-device foreground, background, sync, and long-workout profiles using
the same build configuration and data. Duplicate offloads must start no pass; a burst of offloads
while a pass is running must not chain immediate background passes or lose the latest real update.
Foreground edits must still run promptly, and interruption debt must remain recoverable. Compare
a synthetic two-hour workout with the existing batch
scorer, including gaps, repeats, pause/resume, parameter changes, and both scoring methods. Measure
per-sample CPU, main-thread time, and bytes written, rather than relying on source-level complexity.

Code: `Strand/App/AppModel.swift` — `refreshAfterCompletedBackfill`, `captureWorkoutSample`;
`Strand/App/ActiveWorkoutPersistence.swift`;
`Strand/Data/RescoreBackgroundPolicy.swift`;
`Strand/System/RescoreBackgroundScheduler.swift`;
`Packages/StrandAnalytics/Sources/StrandAnalytics/StrainScorer.swift`.

### 3. Correct HealthKit sport mapping and protect round trips

**Confirmed deterministic mapping defect.**

The picker stores `Stair climber`. The native HealthKit writer recognizes `stairs` but not this
catalogue value, then falls through to `.other`. The inbound map collapses both machine climbing
and ordinary stairs to `Stairs`, losing the distinction and preventing canonical sport matching.
A saved manual workout in the local store uses the affected catalogue value.

**Change:** centralize canonical sport aliases; export the stair machine as `.stairClimbing` and
return a matching canonical catalogue label on import. Keep ordinary stairs distinct. Audit other
catalogue names, especially Strength/Weightlifting, indoor variants, and common aliases. Preserve
source identity, update-key idempotence, and the exclusion of NOOP-authored Health samples.

**Verification:** table-driven outbound/inbound mapping, unknown-label fallback, repeated export,
and overlapping Hevy/Health/detected/manual fixture tests. Preserve original source rows while
resolving one visible workout. Reconcile existing NOOP-authored exports through the existing stable
identifier; do not create a second workout to correct its type.

Apple defines [stairClimbing](https://developer.apple.com/documentation/healthkit/hkworkoutactivitytype/stairclimbing)
for a stair-climbing machine, [stairs](https://developer.apple.com/documentation/healthkit/hkworkoutactivitytype/stairs)
for actual stair workouts, and [stepTraining](https://developer.apple.com/documentation/healthkit/hkworkoutactivitytype/stepTraining)
for a step bench.

Code: `Strand/Data/WorkoutCatalog.swift`;
`StrandiOS/Health/HealthKitBridge.swift` — `activityType(forSport:)`, `sportName`, workout writeback;
`Strand/Data/WorkoutSource.swift`.

### 4. Make waiting, missing data, and provisional strain explicit

**Confirmed ten-minute gate and presentation mismatch.**

The shared scorer accepts 600 dense readings, or at least 20 sparse readings spanning 600 seconds.
Manual capture runs the calculation on each new second but substitutes zero for a refused score.
The workout screen therefore presents the gathering phase like measured zero effort. This explains
a roughly ten-minute delay even when manually started; automatic-detection thresholds are separate.

**Change:** represent insufficient data separately from measured zero, show recording/coverage
progress, and use a clear provisional state if an earlier manual-session estimate is introduced.
The settled/day-score coverage gate must not be lowered incidentally. Use the same HRmax, resting
HR, and method for live and finalized workout scoring; currently live scoring defaults resting HR
to 60 while finalization can use the measured value.

A connected link also does not prove HR delivery. The existing ten-second silence timer clears the
HR display, but there is no HR-specific recovery path or readable-sample age exposed to screens.
The broader watchdog uses any inbound data, so battery/custom traffic can keep it satisfied.
Off-wrist silence must not provoke an automatic reconnect loop.

**Verification:** 599 versus 600 dense samples; sparse windows just below/at ten minutes; true zero;
missing HR; long gaps; live/final parameter parity. Add independent last-readable-sample status,
a clear waiting/paused/error distinction, and a safe explicit recovery action. Check that screen
visibility never changes collection and that off-wrist operation remains quiet.

Code: `StrainScorer.swift` — `strainUncached`;
`Strand/App/AppModel.swift` — `captureWorkoutSample`, `endWorkout`;
`Strand/Screens/LiveWorkoutView.swift` — `effortGauge`;
`Strand/BLE/LiveState.swift` — readable-HR silence handling;
`Strand/BLE/BLEManager.swift` — keepalive and notification restoration.

### 5. Preserve scoring provenance and improve later-data reconciliation

**Confirmed limitations; the reported 26/100 cannot yet be reproduced.**

Effort is cardiovascular load, not a duration-only or muscular-load score. The default Edwards-style
recipe credits zones above half of heart-rate reserve and compresses accumulated load onto a
logarithmic scale. A long lifting workout does not by itself establish a minimum score.
The Home ring displays the daily score; it is a different scope from an individual workout's
Effort. A source/coverage explanation should make that distinction clear before comparing values.

A missing local strap trace also does not establish the coverage used for an imported workout:
HealthKit can score workout-associated HR queried directly from Health, and those samples are not
stored in the local `hrSample` table. Displayed/imported values cannot currently be reconstructed
from that table alone.

A manual score accepted from sparse readings may also stay unchanged after better HR is synced:
manual rescoring primarily selects missing strain or very low calories, and the read model fills
missing strain rather than replacing an existing number using better coverage.

**Change:** record the score's source, recipe/parameters, input revision, and coverage. Mark incomplete
recordings honestly. Recompute supported app-calculated scores when genuinely better input arrives,
while preserving source-authored numbers and avoiding refresh loops. Consider a separate strength
load measure using available sets/RPE as a future feature rather than inflating the HR formula.

**Verification:** an accepted sparse manual score followed by dense backfill; repeat sync;
source-authored versus app-calculated scores; no duplicates; score provenance visible in details.

Code: `Strand/Data/IntelligenceEngine.swift` — manual workout rescoring;
`Strand/Data/Repository.swift` — `reconcileWorkoutHrWithTrace`;
`StrandiOS/Health/HealthKitBridge.swift` — `collectWorkouts`.

## Broader app improvements

- **Hidden chart annotations:** `FullDayChartView` gates its main series task, but its annotation task
  still keys on `refreshSeq` without route/scene activity. Defer sleep/workout annotation reads while
  hidden; reactivate once. Verify zero hidden reads, cancellation, and no stale annotations.
- **Hidden Health chart:** `HeartRateSection` uses an autoconnected one-second timer without consulting
  screen activity. Confirm retained-route lifecycle, stop sampling while hidden, and resume only when
  visible. Keep collection independent of the display timer.
- **Open workout details:** `WorkoutDetailView` holds a value row and loads its trace once with `.task`.
  Refreshes can leave an already-open detail showing older score/coverage. Resolve the row by stable
  identity and refresh affected data by generation while preserving navigation and scroll position.
- **Connection explanations:** distinguish linked, receiving HR, syncing history, paused recovery,
  and off-wrist/no readable signal. Existing timeout messages should avoid attributing a pairing fault
  without evidence.
- **Workout clarity:** show source, coverage, calculation state, and why a score changes after sync.
  A low-confidence number should not look like a completed full-coverage measurement.

## Validation status and next checkpoint

The source audit, read-only store/log review, and stored sport-mapping evidence are complete. An
isolated check compiled the production scorer and memo source against the existing WhoopProtocol
module, extracting only its diagnostic formatting dependency. It confirmed 599 dense samples return
nil while 600 produce a score, and sparse windows at 570 seconds refuse while 600 seconds qualify.
An agent independently checked the existing 600-sample golden score. These are not a full
package-suite run. The agent's SwiftPM test attempt was blocked by an unavailable GRDB fetch
in the network-restricted environment. No product build was required because no product code changed.

Implement and review these as separate batches: reconnect/status reliability; bounded CPU/persistence;
HealthKit mapping/idempotence; workout calculation/coverage; secondary screen refresh fixes. Run the
affected behavioral suites and iPhone simulator build for each batch, then request explicit feedback
before installing another candidate on the physical iPhone.

## Implementation checkpoint — HR stability batch

The first candidate implements the reconnect recovery ordering and routes queued analytics back
through the background scheduler. Queued work retains scope, trigger, fingerprint policy, repair
intent, and persistence callbacks. Explicit edits leave durable forced-pass debt, so a restart does
not incorrectly treat changed settings as unchanged raw data.

Timeout-loop recovery keeps its pause through brief handshake acknowledgements until the same
connection survives the existing healthy window. Recovery is bounded by the existing cooldown,
rather than returning to the fast rescan loop. A failed parked attempt can schedule a single retry
at the remaining cooldown; it does not poll while a passive CoreBluetooth request is outstanding.
Execution while iOS suspends the app remains controlled by the operating system.

Readable-HR freshness now records every valid arrival independently of visible screens. Timer
callbacks compare monotonic sample age before clearing the display; an old callback cannot clear
a newer reading. Home and the full-day page show the retained last-reading age when waiting, and
the full-day page links to device management. This adds no reconnect triggered solely by off-wrist
HR silence, and changes no sensor command or scoring formula.

The candidate also corrects outbound stair-machine/strength aliases, pauses the hidden Health
display timer, and gates full-day annotations on visible activity with cancellation checks. Inbound
Health labels and original source rows remain unchanged.

Still outside this batch: changing the ten-minute calculation presentation, per-second full-workout
checkpoint/score cost, persisted score provenance, and later-data score reconciliation. The user's
clarification prioritizes trustworthy HR collection and leaves the current strain formula intact.

Validation completed for this simulator candidate:

- The Tools suite passed using the requested Python environment: 588 passed, 1 skipped, and 317
  subtests passed. After the final reconnect and scheduler refinements, all four affected host tests
  passed again. These compile the production Swift freshness, reconnect, sport-alias, and scheduler
  helpers and exercise their behavior. App-target XCTest files were updated but were not executed.
- The final `NOOPiOS` iPhone simulator build succeeded with code signing and string extraction
  disabled. No macOS or Android build was run for this iPhone-only fork.
- The signed physical-iPhone candidate also built successfully in `build/iPhone`; it was prepared
  without installing, launching, or replacing anything on the phone. Its staging copy at
  `/private/tmp/pulse-reliability-candidate/NOOP.app` passed strict recursive signature verification.
  The copy omits Finder metadata added by the synced Documents folder.
- Simulator navigation verified Home → heart-rate timeline → Manage devices → return, historical
  sleep annotations, and the Trends and Sleep tabs. The demo has no live strap, so it does not
  validate HR delivery, Bluetooth recovery, or sustained phone energy use.
- Documentation lint, intended-change localization checks, and `git diff --check` passed. The two
  pre-existing localization-catalog edits retain their exact pre-build hashes. Analytics package
  formulas are unchanged.

Physical validation remains pending: approve the candidate installation, then verify live HR through
foreground/background transitions, a disconnect/reconnect, and a longer workout. Compare CPU and
thermal behavior during sync and workout capture; a simulator build cannot establish those results.
The phone's installed app has not been replaced during this implementation.

The candidate changes only the iPhone fork's runtime behavior; no stored schema, cross-platform
backup key, or score formula is changed. Outbound HealthKit aliases apply to Apple's exporter only.
Two older conditional full-history repair entry points also remain outside this batch: startup
history repair can return while the engine is busy, and timestamp healing calls its full-history
pass directly. The audit found no evidence that either path triggered this phone incident.

Apple's [rendering-efficiency guidance](https://developer.apple.com/documentation/xcode/improving-your-app-s-rendering-efficiency)
supports reducing unnecessary view work. Its [thermal-state guidance](https://developer.apple.com/documentation/xcode/responding-to-power-notifications)
also covers discretionary CPU, I/O, and location work; pausing decoration alone does not bound them.

## Follow-up — daily energy and activity inspection, 15 November

The daily Calories card preferred imported active energy, but the HealthKit reader excluded all
app-authored samples, including energy attached to exported Pulse workouts. A read-only phone-store
snapshot confirmed the imported daily figure omitted a separately saved manual workout. The fallback
is a different quantity: the existing HR-derived daily estimate includes supported resting energy.
No calorie or strain formulas were changed.

The iPhone bridge now reads the all-source Health active-energy aggregate for this metric only.
Workout imports, HR imports, and observer anchors retain the own-source exclusion. Workout summaries
are never added to the aggregate. A bounded energy re-read runs after workout export, including on
the background write-back path; ending a captured workout requests that existing write-back hook.

`replaceAppleActiveEnergy` updates only the source/window's active-energy column and its matching
metric-series points in one transaction. It preserves other daily fields, distinguishes zero from
missing data, removes obsolete days in a replacement snapshot, and skips unchanged snapshots.
Committed changes invalidate Home and detail reads without running analytics. A failed read leaves
the last snapshot intact; a wholly empty Health window also retains cached energy because
[HealthKit does not disclose read authorization](https://developer.apple.com/documentation/healthkit/hkhealthstore/authorizationstatus(for:)).
Consequently, deleting every energy reading in an entire query window cannot be distinguished from
withheld access and does not clear the cache through this bridge path. The fallback card is labelled
Estimate rather than Active energy.

Activity details now reuse `OverviewHRChart`, the same chart as Deep Timeline, with the workout's
exact time bounds and existing HR buckets. The chart has a full-size interaction overlay and a
simultaneous location tracker so a stationary hold can show the readout before dragging. It retains
the existing long-press gate, release behavior, chart height, and activity-specific accessibility label.

Validation: five in-memory storage tests pass, including repeated replacement, isolation, invalid
input, and an injected database failure proving rollback across both read surfaces. Twenty-two chart
domain/annotation/time-axis tests pass. Final simulator and signed-iPhone builds pass. The activity
layout was viewed with synthetic simulator HR; final gesture verification was limited by Device Hub
automation errors/timeouts. Real HealthKit aggregation and the physical touch interaction remain for
the next explicitly approved phone installation. The requested Python environment ran the Tools suite:
588 passed, 1 skipped, and 317 subtests passed. Localization, documentation lint, parity inventory,
and whitespace checks passed; the two pre-existing catalog edits retained their exact hashes.

The new store operation is used only by the iPhone HealthKit bridge. Exact platform-specific entries
and derived inventory were updated in the parity registry; Android, schema, and backup keys are unchanged.
