# Changelog

Notable user-facing changes for **IONIQ Telemetry** for iOS (`com.fmz.IoniqTelemetry`).
Follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Two numbers identify a build: the `MARKETING_VERSION` a tester sees in TestFlight
(`1.0.12`) and the `CURRENT_PROJECT_VERSION` build number. App Store Connect rejects
any marketing version that is not strictly higher than the **previously approved**
version, and any build number it has already seen — which is why `project.yml` holds
the current marketing version and the release workflow generates the build number
from a timestamp unless one is passed in.

The App Store "What's New" text lives in `store_assets/changelogs/<locale>/default.txt`,
set on the App Store version by `scripts/asc_promote.py` (generated as a version record
in App Store Connect, it is not part of the binary). This file is the longer record,
including TestFlight-only builds.

## [Unreleased]

Nothing yet.

## [1.0.12] — unreleased — build 22

Prepared, not submitted. `project.yml` still carries 1.0.11/21 until a release is
actually started; the notes and changelog below describe the auto-connect feature
that is on `main`.

Auto-connect, the same feature the Android release shipped — and the same reason:
a session only existed after somebody tapped Connect, so the drives that were never
logged were exactly the ones where the phone stayed in a pocket.

### Added

- **Auto-connect.** Save a BLE adapter once and the app arms a standing Core Bluetooth
  connection request: when the car wakes, iOS relaunches the app in the background to
  hand the link back, the ELM327 handshake runs (a power-cycled adapter is back at
  factory defaults), and polling starts — no app open, no tapping Connect.
- **Settings → OBD → Auto-connect** switch, shown only for BLE adapters and only once
  one is saved, with the last-connected time next to it so a stale saved address is
  visible rather than mysterious.
- Localized strings for the new switch and status text in the existing String Catalog.

### Changed

- The app creates its Core Bluetooth central manager at launch instead of on the first
  scan, so the Bluetooth permission prompt appears at first open rather than at
  "Find Adapter". Restoration is only possible for a manager that exists at launch.
- While a connection request is parked the reconnect supervisor stands down — re-scanning
  every backoff cycle would fight iOS for a result the app is woken for.

## [1.0.11] — 2026-10-30 — build 21

TestFlight.

- Notification taps no longer abort the app (SIGABRT fixed in 1.0.10's follow-up).
- TestFlight upload job fails when Apple rejects the upload, instead of reporting green.

## [1.0.10] — 2026-10-28 — build 20

TestFlight.

- Simplified Chinese String Catalog and a language row in Settings.
- Current AI provider models; DeepSeek on the Responses API with thinking off.

## [1.0.2] — 2026-08-28 — build 21

TestFlight.

- Manual signing scoped to the app target's Release config, so SPM package targets build.

## [1.0.1] — 2026-07-30 — builds 18–20

TestFlight.

- First uploads: dashboard, trip detail, plan and settings screens.
