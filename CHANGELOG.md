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

## [1.0.15] — 2026-12-16 — build 25

Full RHD and LHD steering-side support across every supported E-GMP vehicle.

### Added

- **Steering Side (`LHD` / `RHD`) in Settings & Dashboard.** Added `DriveSide` to `UserPreferences` (auto-defaults to RHD for RHD regions/timezones such as Malaysia, Singapore, UK, Australia, and Japan) with a segmented picker in Settings → Vehicle and a synced 1-tap `RHD`/`LHD` pill on the Doors & Locks visualizer.
- **Physical left/right door & belt mirroring.** Correctly maps BCM driver/passenger bits (`0x20`/`0x08` driver, `0x10`/`0x04` passenger) onto the right side of the 2D cabin silhouette for RHD cars and left side for LHD cars.

## [1.0.14] — 2026-12-16 — build 24

Read-only IGPM/BCM door & lock monitoring, walk-away unlocked alerts, and upgraded Dashboard & CarPlay UI.

### Added

- **Doors & Locks 2D cabin visualizer (BCM `0x770`, read-only).** Added `22BC04` (FL/FR lock status) and `22BC03` (FL/FR door open, hood open, seatbelts) across all E-GMP profiles, with a top-down cabin silhouette card and open/unlocked safety banners on the Dashboard.
- **Walk-Away Unlocked Alert.** `WalkAwayLockMonitor` posts a time-sensitive notification once if BLE disconnects after parking while doors are unlocked or a door/hood is left open.
- **Extra BMS `220101` telemetry.** Added Max/Min cell indices (`#max/#min`) to the Cell Δ metric tile plus lifetime `CEC`/`CED` kWh counters.
- **CarPlay enhancements.** Vehicle tab now displays **Doors** status (promoting open door/hood alerts to the top), and Charging tab adds **12 V Aux** and **Lifetime charged (CEC kWh)**.

## [1.0.13] — unreleased — build 23

iPhone Duo support: the app now uses the 7.6" inner display instead of running
letterboxed in an iOS 26 compatibility window, and gains layouts for the width.

### Added

- **`AdaptiveLayout` (CoreUI).** The layout arithmetic as pure functions:
  `columns(for:)` maps a container width onto a grid column count (393/466 pt → 2,
  626 → 3, 890 → 4), `usesTwoColumns` gates split layouts on regular horizontal size
  class plus a 580 pt threshold, and `divisionGap` widens a column gap to clear a
  fold's reserved division region. `AdaptiveMetricsGrid` wraps the common case.
- **Live width measurement without a `GeometryReader` in the view tree.**
  `measureWidth` uses `onGeometryChange` on iOS 18+ and falls back to a
  `GeometryReader` background preference on iOS 17, so unfolding re-lays out without
  adding a layout pass to every card.
- **Per-screen wide layouts.** Dashboard and Plan split into two columns; Trips
  becomes a `NavigationSplitView` with the drive list as sidebar and
  `TripDetailView` as detail, selection highlighted and cleared on delete; Settings
  caps its grouped form at 600 pt.
- `AdaptiveLayoutTests` — the width→column table, clamping on invalid/extreme
  widths, the two-column gate, and the fold-gap fallbacks.

### Changed

- **Dynamic Type is capped at `accessibility1`** app-wide, so in-car telemetry cards
  stay glanceable and never clip on either display.
- **The release workflow prefers Xcode 27** and falls back to 26 with a warning, and
  now asserts the archive's own `DTSDKName` matches the SDK it selected. Without
  that check a runner rollback re-letterboxes the inner display with a green run.

## [1.0.12] — 2026-12-03 — build 20261203071919

TestFlight.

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

### Fixed

Ported from the Android 1.0.21 correctness pass — the CarPlay screen had its own copies
of Android Auto's range, reach and charge-forecast maths, and inherited every bug fixed
there. They now live in `CarPlay/CarPlayMetrics.swift` with the same guards, so the two
platforms cannot drift again.

- **A cleared or unresolved pack size no longer renders as `inf`.** Range divides by
  `usableKwh`, and a profile that resolves to 0 (or a custom override the user cleared)
  produced ±Infinity, which the status template dutifully displayed. It now reads `--`.
- **Charger reach is "unknown" instead of "out of range" when the inputs cannot support a
  call.** The same division produced `-infinity` arrival SOC, which ranked as a confident
  *out of range* — worse than admitting it does not know.
- **Every CarPlay distance honours the unit setting.** The status tile, charger rows,
  trip rows, plan stops, remaining distance and the occupancy alert all appended a
  hardcoded " km", so an imperial driver was told a metric figure on the one screen they
  read while driving. Consumption follows too (`kWh/100 km` vs `mi/kWh`).
- **Charge-time rows no longer vanish, and only claim "Reached"/"Full" when they are.**
  "To 80%" / "To 100%" previously disappeared whenever a forecast was impossible
  (unplugged, SOC unknown, power ≤ 1 kW); they now distinguish a forecast (`N min`), no
  data (`—`) and genuinely at target.
- **Template item counts are clamped to the documented caps** (`CPInformationTemplate`
  10 items, `CPPointOfInterestTemplate` 12 points). Over-limit content is dropped
  silently by the host, so an over-full status screen just loses rows with no error.

### Added

- **The car screen is localised.** Every CarPlay string — template titles, the six
  status rows, charging rows, charger subtitles and buttons, trip/plan rows, the
  range and occupancy alerts, and the connection labels — now goes through the String
  Catalog instead of a hardcoded English literal, with 55 new keys translated to
  zh-Hans. A driver with the app in Chinese was reading an English head unit. Android
  Auto still has this gap; the same keys can drive it.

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
