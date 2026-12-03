# Pulse AltStore signing (free Apple ID)

Owner installs Pulse with **AltStore** on a **free** Apple Developer account. Free profiles last
about seven days. AltStore refresh is the normal renewal path. Xcode is the fallback when signing
or HealthKit breaks.

Do not commit Apple IDs, team IDs, UDIDs, recovery keys, or personal diagnostics.

## Symptoms and causes

### AltStore says "Refreshed" but opening Pulse says expired / no longer available

This is usually **not** a Pulse bug. Common causes:

1. **Developer trust / certificate invalid** — Settings → General → VPN & Device Management needs
   Trust again after a cert revoke or OS prompt. AltStore can still report a refresh while iOS
   rejects the signature on launch.
2. **Refresh updated AltStore's UI, not the runnable seal** — network/anisette glitches or a partial
   resign leave My Apps looking fresh while SpringBoard still has a dead signature.
3. **Two Pulse installs** — AltStore refreshed one bundle id; the home-screen icon opened was the
   other (`dev.pulse.companion.noop` from Xcode vs `dev.pulse.companion.noop.<TEAMID>` from AltStore).
4. **Clock / connectivity** — certificate validity checks need a sane date/time and reachability to
   Apple during verification.

**Recovery:** re-trust the developer app in Settings, unlock the phone, Refresh once more in
AltStore, then open the AltStore-managed Pulse. If launch still fails, delete only the broken
AltStore copy and reinstall from the Pulse source (see HealthKit warning below).

### Apple Health: "profile that lacks the Apple Health capability"

Pulse checks `embedded.mobileprovision` for `com.apple.developer.healthkit`
(`HealthKitBridge.hasHealthKitEntitlement`). The unsigned IPA **does** request HealthKit
(`Tools/prepare-ios-sideload-app.sh`, AltStore `appPermissions.entitlements`).

**Why it worked, then broke after reinstall:** AltStore **Refresh** reuses an App ID that already
has the HealthKit *feature* enabled at Apple, so HealthKit stays in new profiles. **Delete +
re-trust + reinstall** registers a fresh App ID/profile. AltSign does not reliably map the
HealthKit entitlement to Apple's App ID feature on that fresh registration, so the new profile
omits HealthKit even though the IPA still asks for it. Same Apple ID; different registration.

Upstream context: AltStore/AltSign HealthKit feature registration has been incomplete
(e.g. attempts to preserve HealthKit on resign in altstoreio/AltStore drafts). Do not assume a
plain AltStore reinstall restores HealthKit on a free team.

## Fix: prime HealthKit on the AltStore App ID (agent runbook)

Use when the AltStore-managed Pulse opens but Apple Health shows the missing-capability message.
Keep an Xcode-signed `dev.pulse.companion.noop` install as backup until AltStore HealthKit is
verified. Obtain explicit owner approval before installing on the phone.

### 0. Facts to collect

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun devicectl list devices
xcrun devicectl device info apps --device <UDID> | grep -i pulse
```

Note the AltStore-style bundle id (usually `dev.pulse.companion.noop.<TEAMID>`) and the Xcode
bundle id (`dev.pulse.companion.noop`). Read `DEVELOPMENT_TEAM` / prefix from the owner's local
`Config/BundleIdSecrets.xcconfig` (gitignored) — do not commit it.

### 1. Temporarily retarget `project.yml` to the AltStore ids

Replace only for this build (revert afterward):

- `APP_GROUP_ID` → `group.dev.pulse.companion.noop.staging.<TEAMID>`
- app `PRODUCT_BUNDLE_IDENTIFIER` → `dev.pulse.companion.noop.<TEAMID>`
- widget `PRODUCT_BUNDLE_IDENTIFIER` → `dev.pulse.companion.noop.<TEAMID>.widgets`  
  (must be prefixed by the parent app id or `ValidateEmbeddedBinary` fails)

### 2. Generate, build, confirm HealthKit on the profile

```sh
xcodegen generate
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -project Strand.xcodeproj -scheme NOOPiOS \
  -destination 'platform=iOS,id=<UDID>' \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  -derivedDataPath /tmp/PulseAltStorePrime -configuration Debug build
```

Confirm the embedded profile contains HealthKit:

```sh
APP=/tmp/PulseAltStorePrime/Build/Products/Debug-iphoneos/NOOP.app
security cms -D -i "$APP/embedded.mobileprovision" \
  | plutil -extract Entitlements xml1 -o - - \
  | plutil -p - | grep -i healthkit
```

Expect `com.apple.developer.healthkit` → true. That Xcode automatic-signing pass enables the
HealthKit feature on Apple's App ID for `dev.pulse.companion.noop.<TEAMID>`.

### 3. Install the primed build, then enroll in AltStore

```sh
xcrun devicectl device install app --device <UDID> "$APP"
xcrun devicectl device process launch --device <UDID> 'dev.pulse.companion.noop.<TEAMID>'
```

Xcode installs are **not** AltStore-Active. Owner must Install/Get Pulse again from the Pulse
AltStore source so AltStore resigns and lists it under My Apps as Active. Because the App ID now
has HealthKit, that AltStore resign should keep the capability.

Verify in-app: Apple Health no longer shows the missing-capability copy. Then delete the backup
Xcode-only copy (`dev.pulse.companion.noop`) if desired.

### 4. Revert tree

Restore `project.yml` identifiers to `$(BUNDLE_ID_PREFIX)` forms, run `xcodegen generate`, leave
no TEMP prime strings committed.

## Ongoing owner guidance

- Prefer AltStore **Refresh**; avoid delete/reinstall after re-trust when possible.
- After any re-trust: confirm Trust in Settings, Refresh, then open Pulse once before deleting
  backups.
- After any reinstall that drops HealthKit: repeat the prime runbook (or use a paid Apple
  Developer Program membership and enable HealthKit on the App ID in the developer portal).
- Distribution IPA/source rules remain in [`docs/PULSE_DISTRIBUTION.md`](PULSE_DISTRIBUTION.md).
