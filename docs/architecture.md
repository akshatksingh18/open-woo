# Architecture

What the app is, how data moves, what each folder owns and where to make a change.
[CONTRIBUTING.md](../CONTRIBUTING.md) holds the rules a change must keep.

An iPhone-only Flutter app (release/AOT, iOS 15+). It talks to the band over Bluetooth LE, stores
everything in on-device SQLite and computes recovery, strain, sleep, HRV and related metrics locally.
There is no backend. Barcode lookups and map tiles are the only network requests. Steps come from
the phone (`CMPedometer`); the live band stream is 1 Hz heart rate only.

Read versions from source, never from docs: `version:` in `pubspec.yaml`, `kAlgoVersion` in
`lib/compute/derivation_engine.dart`, `schemaVersion` in `lib/data/db.dart`.

## Data flow

```
band (BLE) ──► lib/ble ──► lib/data (SQLite ledger) ──► lib/compute ──► day_result / metric_series
   ▲             │              ▲                            │                 │
   │       live HR (RAM)        │ phone steps, GPS, food,    │ packages/       ▼
   └── ACK after commit         │ body, manual entries       │ analytics   lib/data/local_repository_impl
                                                                                │ (read seam)
                                         lib/state/app_state.dart ◄─────────────┘
                                                    │
                                                 lib/ui2 (screens)
```

1. **Connect and drain** (`lib/ble/ble_engine.dart`). The engine pairs (iOS AccessorySetupKit),
   connects, streams live heart rate and drains the band's flash history. Each history chunk is
   decoded by `packages/protocol` and committed with its cursor in one transaction **before** the
   HISTORY_END ACK, because the ACK lets the band trim its flash. An END that arrives while history
   is inactive returns without trimming.
2. **Store** (`lib/data/db.dart`). Decoded 1 Hz rows land in `decoded_onehz` and beats in
   `decoded_rr`; undecodable frames go to `raw_archive`. Phone steps (`live_coverage`), GPS routes,
   food, body, sessions and manual entries have their own tables.
3. **Derive** (`lib/compute/`). `substrate.dart` is the single decode point from stored rows to a
   per-day `Substrate`. `derivation_engine.dart` schedules days, runs the per-day pipeline
   (`onehz_pipeline.dart`, off the UI isolate) and cross-day work, and writes immutable `day_result`
   rows keyed by `(day_id, algo_version)` plus `metric_series`. Formulas live in
   `packages/analytics`.
4. **Read** (`lib/data/local_repository_impl.dart`). Turns stored results into screen shapes and
   computes nothing on read.
5. **Orchestrate and show.** `lib/state/app_state.dart` is the single ChangeNotifier wiring BLE,
   storage, derivation, phone sensors, workouts and notifications. `lib/ui2/` holds every screen.

**Background.** iOS wakes the app through CoreBluetooth restoration (`lib/ble/ios_ble_restore.dart`,
`ios/Runner/BleRestoreManager.swift`) and two background tasks (`lib/sync/ios_bg_task.dart`). These
are bounded opportunities, never a correctness requirement. Headless drains serialize through
`HeadlessSyncGate`; heavy derivation waits for the foreground or a processing task
(`lib/compute/derive_scheduler.dart`).

## Source areas

| Area | Owns |
|---|---|
| `packages/protocol/` | Bytes: GATT profiles, framing, CRC, opcodes, record decoders. Pure Dart. |
| `packages/analytics/` | Metrics: HRV, sleep staging, readiness, strain, energy. Pure Dart. |
| `lib/ble/` | Link state machine and drain (`ble_engine.dart`); pure policies in `ble_state.dart`; bands in `adapters/`. |
| `lib/sync/` | Sync policies (`sync_policy.dart`), headless and background entries, paired device, file log. |
| `lib/data/` | `db.dart` (schema ladder, SQL), one `*_store.dart` per concern, the read seam, backups, food/body/lift stores, and `day_label.dart` for local day labels. |
| `lib/compute/` | Substrate, pipelines, derivation engine and scheduler, sessions, streaks, upkeep. |
| `lib/state/` | `AppState` with its concern mixins in `app_state_<name>.dart` parts; the one source of truth for the UI. |
| `lib/notify/` | `NotificationCenter.emit` (the single emitter), fire-once keys, alert policies. |
| `lib/gps/` | Route recording, run and walk measurements, splits, best efforts. |
| `lib/platform/` | Native channels: phone pedometer, motion activity, signing profile. |
| `lib/import/` | Encrypted backup and third-party export importers. |
| `lib/ui2/` | Design system (`theme.dart`, `grammar.dart`, `charts.dart`), `screens/`, `activity/`, `profile/`, `onboarding/`. |
| `ios/Runner/` | `AppDelegate.swift` bridges, BLE restore, background scheduler. |
| `tool/` | Algorithm contract, coverage and caller tooling, the iOS project and payload validator. |
| `test/` | Tests in folders that mirror `lib/`; `test/contracts/` holds cross-cutting source rules, `test/support/` shared fakes. |

The largest and most bug-prone files are `app_state.dart`, `db.dart`, `derivation_engine.dart`,
`ble_engine.dart` and `local_repository_impl.dart`. Review changes there with extra care.

## Where to change what

| Change | Where | Also |
|---|---|---|
| New opcode or record | `packages/protocol` | Wire it into **every** decode path (`ble_engine`, `db`, `substrate`). |
| New or changed formula | `packages/analytics` | `kAlgoVersion` bump and changelog; update `packages/algorithm-contract.json`. |
| New stored data | `lib/data/db.dart` | Additive, idempotent `if (oldV < N)` step plus `_repairOpenSchema`; add the table to the backup, restore and wipe lists. |
| New derived value | `lib/compute` (orchestration only) | Absent input stays absent; repeated derivation must be idempotent. |
| New screen or layout | `lib/ui2` | Follow [DESIGN.md](../DESIGN.md) and [lib/ui2/README.md](../lib/ui2/README.md). |
| New notification | `lib/notify` | Only through `NotificationCenter.emit` with a fire-once key. |
| New native capability | `ios/Runner` + `tool/personal_ios.py` | Update the payload validator and its tests. |
| New band | `lib/ble/adapters/_registry.dart` | See below. |

## Bands

`BandEntry` holds a band's identity, UUIDs and record layout, and its `BandWireCommands` its
command bytes. `kBandGen4` and `kBandGen5` are pinned byte for byte by
`test/ble/adapters/band_registry_test.dart`, and the AccessorySetupKit plist entries are generated
from them.

Behaviour that differs by generation still branches in the engine: the gen5 hello, advertising name,
battery-pack follow-up, record dispatch, deep buffers, `sendInit`, alarm pre-arm, `runAlarm` and the
buzz pattern. Three things look alike and must stay separate: `setClockDriftGated` and
`burstCountGateEnforced` answer different questions although both differ by generation today, and
`_maybeAugmentClockEpoch` keys on the received opcode rather than the band.

## Decisions worth knowing

- A refused alarm write shows the failure and keeps the previous state.
- A finished session and its trace and splits commit in one transaction.
- Undo after deleting food restores the exact stored row (`DeletedFoodEntry`).
- Sleep corrections preserve the original result and pinned scores; Today withholds the prior night
  until the new one exists.
- Imports carry `sleepSource`, so imported sleep is not treated as band-measured.
- The gen4 R10 historical decoder accepts up to eight beat intervals; more emits none.
- Unknown step coverage withholds the step-calorie comparison.
- "What changed" uses the latest algorithm break on or before the shown day.
- Dialogs own their text controllers, so closing one cannot use a disposed controller.

Some code has no production caller on purpose: the component gallery, typed fallbacks in producers,
abstract-final namespaces, `BandEntry.notify`, the `Observation` model and test seams.
[known-limits.md](known-limits.md) lists uncalled code that could go.
