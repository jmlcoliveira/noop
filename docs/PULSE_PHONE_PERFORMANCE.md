# Pulse Home performance: physical-iPhone review

## Recording and observations

On 11 November 2026, the owner authorized testing the installed app on an iPhone 15 Pro Max
running iOS 27.2. The app was already running as a Debug build under Xcode. No replacement app
was installed, no data was edited, and no Bluetooth settings or commands were changed.

The dashboard was visible during the inspected portion of a Time Profiler recording. Direct
attachment by process ID/name failed; an all-process recording succeeded and was filtered locally
to the Pulse app process. Raw traces and exports remain in the ignored `build/` directory.

| Measurement | Recorded result |
| --- | --- |
| Recording duration | 31.496 seconds, with a requested 30-second capture limit |
| Pulse main-thread sample weight | 22.609 seconds |
| Pulse detected stalls | 12 hangs/microhangs above the 250 ms reporting threshold |
| Longest detected stall | 955.01 ms |
| Sum of detected stall intervals | 3.881 seconds |
| Main-thread samples containing `TrendsView.date(_:)` | About 27.9%, within `yearStrip` preparation |
| Device thermal state | Serious throughout the recording |

Sample weights describe a statistical CPU profile, not exact method durations or an FPS reading.
The Debug configuration, attached debugger, device mirroring, profiler, and serious thermal state
limit comparisons with normal Release use. The trace does not establish what caused the heat.

Date parsing appeared in about 39–41% of main-thread samples within nine of the eleven microhangs,
and about 19% in the other two. It did not appear in samples within the longest, 955 ms hang.
The calendar is therefore a measured optimization target, not a complete explanation of every stall.

Device Hub displayed the phone but did not reliably forward the attempted scroll/tap actions.
Consequently, this is not a controlled scroll-latency benchmark. A repeatable manual interaction
sequence is still needed for before/after comparisons. Xcode's existing console also contained
`Gesture: System gesture gate timed out` and repeated `Update NavigationAuthority bound path tried
to update multiple times per frame` messages. Their timestamps were not correlated to individual
stalls, so they are leads rather than established causes.

## Targets identified by the recording

### 1. Retain the prepared Trends year calendar

**Measured hot path:** `TrendsView.yearStrip` maps at least a year's rows on each evaluation,
parses their day strings, and creates new `RecoveryDay` values. `YearHeatStrip.init` then sorts
the days and builds week columns. Both day and week identities currently use fresh UUIDs.
This work appeared strongly in the phone trace despite Home being visible.

Cache the parsed days, scored-day count, and prepared week layout by repository identity, data
generation, selected range, and relevant locale/calendar inputs. Reuse stable day/week identities.
Retaining only parsed dates would leave sorting, grouping, and identity churn in the render path.
The existing Trends resolved-metric and weekly-digest caches provide an invalidation pattern.

Check identical dates, scores, ordering, month labels, and empty states against the current output.
Cover W/M/3M/6M/1Y/ALL, same-count data corrections, data refresh, repository replacement, and
locale/time-zone changes. Unrelated repository publications should not rebuild the calendar.

Relevant code: `Strand/Screens/TrendsView.swift` (`yearStrip`, `ResolvedCache`),
`Packages/StrandDesign/Sources/StrandDesign/YearHeatStrip.swift`.

### 2. Remove Home's per-scroll-frame root invalidation

**Code finding:** the heart-rate card reports its CGRect in the scrolling coordinate space.
`LiquidTodayView` assigns that rectangle to root `@State` through `onPreferenceChange`, although
it is read only when a day swipe ends, to exclude chart interactions. Scrolling changes the
rectangle on every frame and can invalidate the whole dashboard.

Keep the current gesture exclusion rectangle in a non-publishing reference, or localize the
gesture hit test to the chart container. Geometry must remain current without triggering a
dashboard redraw. Also isolate continuous positive pull-to-refresh offsets from the main content;
only refresh/haptic transitions need to reach the dashboard owner.

Compare root body-update counts during scrolling. Verify day swipes, chart scrubbing, pull-to-sync,
tap targets, calendar navigation, and scroll-to-top still behave identically.

Relevant code: `Strand/Liquid/LiquidTodayView.swift` (`heartRateCardFrame`, `daySwipeGesture`,
`handlePull`, and the two geometry preferences).

### 3. Defer offscreen cards and narrow inactive-tab work

**Code finding:** Home's actual section stack remains an eager `VStack`. Its live HR chart can
contain a 60 Hz decorative timeline even when below the fold. Both the tab shell and Trends also
observe the whole repository; inactive tabs have no explicit work gate. Lazy scroll containers
alone do not prevent computations performed while constructing their child view values.

Make Home's section stack lazy and pause decorative work outside the visible viewport. Give
inactive tabs an activity signal and defer expensive preparation/reloads until needed. Remove
the tab shell's broad repository observation where it only needs a refresh action. Preserve each
tab's navigation path, range selection, expanded cards, and scroll position; do not unmount tabs
as a shortcut. Refresh deferred data when its tab becomes active again.

Relevant code: `LiquidTodayView.body`, `LiquidThread`, and `StrandiOS/App/RootTabView.swift`.

### 4. Reduce competing gestures and thermal animation load

The ancestor tab-swipe recognizer remains enabled on Today and only ignores its result in
`onEnded`. Disable that recognizer through its existing gesture mask while Today owns day
swipes. Verify vertical scrolling, day navigation, and interactive back gestures before treating
the system gesture timeout as resolved. No unconditional navigation-path update loop was found;
the navigation warning needs separate reproduction before changing routing.

Consider posing decorative timelines still at serious/critical thermal state, alongside the
existing Reduce Motion and Low Power rules in `NoopMotionState`. Restore motion when the device
cools. This should affect decoration only, preserving live readings and collection behavior.

## Validation sequence

1. Implement the calendar cache and geometry isolation independently; keep their diffs reviewable.
2. Run output-parity and invalidation fixtures, the affected Swift package/app checks, and the
   required Python suite. Review Home and Trends in the simulator.
3. With the owner's explicit approval for any phone update, repeat the same physical-device
   interaction sequence on an optimized build. Compare the same build configuration and data.
4. Record both a cooled-device run and a sustained-use run. Compare main-thread samples, detected
   stall count/duration, calendar rebuild count, root body updates, and animation hitches.

No speedup or target FPS is claimed before that comparison.

## Implemented checkpoint

The `pulse/home-performance` branch implements the four targets above:

- Trends retains a prepared calendar layout, stable day/week identities, and cached month labels.
  Inactive Trends roots defer calendar, summary, and weekly-digest preparation until activation.
- Home retains gesture geometry without publishing a dashboard state change on every scroll frame.
  A separate leaf owns continuous pull-to-refresh offsets; the actual card stack is lazy.
- The tab shell passes a visibility signal without observing repository publications. Home, Sleep,
  Trends, and Coach defer their expensive startup/reload work while hidden. Navigation stacks and
  tab selections remain mounted; in-progress Coach replies can finish after changing tabs.
- Today's ancestor tab-swipe recognizer is disabled during recognition. Decorative motion and its
  sensor pause under serious/critical thermal pressure, then resume when the shared policy permits.

The subsequent heart-rate request is included in the same checkpoint. Home subscribes to live HR
only while the tab is active and at least a quarter of the card intersects the viewport. Historical
data remains available. The full-day page isolates a larger live BPM readout to its own visible leaf,
and distinguishes disconnected, waiting, and live states. Bluetooth collection and storage are
unchanged; this gate controls UI observation, not recording.

The full-day chart retains its existing plot while a same-context zoom read settles, rejects stale
completions, and keeps the gesture host mounted across empty intervals. The plot and statistics
footer keep a stable height. Pinch/pan reads debounce until the interaction settles; zoom buttons
and a persistent Reset control provide an additional way to navigate. Changing the metric, day,
source scope, or device cannot retain records under the wrong label.

### Validation completed

- iPhone simulator app build passed, with code signing disabled.
- All 150 StrandDesign tests passed. New behavioral fixtures cover calendar output/identity/cache
  invalidation, thermal policy, chart-domain stability, query cancellation, and plot retention.
- The calendar's 1,000-render fixture performs one preparation and 365 date parses with the cache,
  versus 1,000 preparations and 365,000 parses without it. A data-generation change rebuilds once.
  This is a work-count comparison, not a measured device speedup.
- The required Python environment ran the Tools suite: 584 passed, one skipped, 317 subtests passed.
- Simulator navigation verified Home's graphical calendar/day changes, scrolling, Trends range
  changes and calendar content, and retained Home scroll position after switching tabs. Sleep
  activated with its seeded night. The full-day page's disconnected/empty layout was inspected.
- Source hygiene and the translation audit validate the intended patch independently of unrelated
  Xcode-generated string-catalog extraction changes in the working tree.

The simulator has no connected strap; actual incoming live packets and physical pinch behavior
require the owner's phone feedback. The earlier system console warnings are not claimed to be
fixed universally by these changes.

### Approved phone installation

After explicit approval on 11 November 2026, the signed Debug build at `1eb6fb98` was installed in
place on the same iPhone 15 Pro Max. Bundle identity remained `dev.pulse.companion.noop`; the
development version/build remained 12.1.0 (439). No uninstall, demo seeding, preference override, or
manual history edit was performed. The normal app launch succeeded, its Home content remained
available, and the connected-device indicator progressed through syncing to connected.

Device Hub displayed the new app but again did not reliably forward the attempted scroll/tap
inputs. Physical scrolling and two-finger pinch behavior therefore await direct wearer feedback.
The app was launched without an attached Xcode debugger for the follow-up recording, so this run
is not a controlled comparison with the earlier debugger-attached baseline.

The follow-up Time Profiler capture lasted 31.447 seconds. Pulse remained running throughout the
capture; its main-thread statistical sample weight was 7.895 seconds and all-thread sample weight
was 18.095 seconds. The Hangs instrument reported no Pulse stalls above its 250 ms threshold.
Thermal state remained Serious. These are diagnostic observations from one short, uncontrolled
run; they do not establish an FPS improvement or validate the unobserved physical gestures.
Direct process attachment again failed, so the successful recording targeted all processes and
was filtered locally to Pulse. Trace export also emitted an overlapping-dylib warning for the
unrelated system `tailspind` process. Raw traces, exports, and the Pulse-only summary remain in
the ignored `build/` directory.

Apple's guidance supports [reducing expensive and frequent SwiftUI updates](https://developer.apple.com/documentation/xcode/understanding-and-improving-swiftui-performance)
and [reducing CPU/GPU work under serious thermal pressure](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum/serious).
