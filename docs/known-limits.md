# Known limits and ideas

The project is finished. This page lists what was never verified, known issues left as they are,
work that was dropped, and ideas for a fork. Nothing here is planned.

## Never verified on hardware

Linux tests and a macOS build cover the source. These need a real phone and band, and the full list
was never completed for the final build:

- Pairing, denial and reconnect; range loss and return while locked; CoreBluetooth restoration;
  background tasks; overnight sync; reboot of phone and band.
- GPS and voice cues with the screen locked; notifications; the Pushups home region.
- Camera and photo restore, encrypted restore on a second phone, several natural signing renewals.
- VoiceOver, and the largest text sizes by hand.
- Gen5 bands (5.0 and MG), generic heart-rate straps and Oura.

## Accuracy

Every score is a local estimate that was not compared with a reference device.

- **HRV:** a five-minute window does not mean five minutes of verified beats, and continuity across
  corrected beats is unproven. Respiration gaps share that limit.
- **Sleep stages:** light against deep is the weakest split. Posture, quiet-day strain and wear
  detection are unvalidated.
- **Gen4 skin temperature** is an unverified optical-block value, so it is not used as a
  temperature. **SpO2** is refused: red and infrared counts are not enough.
- **Calories** are budgeting estimates ([metrics-map.md](../metrics-map.md)).
- **Retention:** raw observations are pruned after about three days, so older days cannot be
  re-derived from scratch.
- Large databases and long histories were not performance profiled.

## Known issues

| Area | Issue |
|---|---|
| Food | The general Log action can pick the wrong meal. Trace every entry point; an explicit choice must win and the viewed date must stay |
| Naps | The stored nap total counts a nap with unknown duration as zero (the row itself says Detected) |
| Sleep | `_derivePreparedDay` stores `onset_ms`/`offset_ms` directly, but `_storedSleepHistory` expects an envelope, so that history is ignored; its query also omits `sleepWindowRows.before` |
| Workouts | A suggestion hidden by a manual session comes back if that session is deleted or moved |
| Workouts | A session stored with end time 0 shows an epoch date in its summary; no current path creates one |
| Calories | A wake-only day without resting HR withholds active calories without giving the reason |
| Steps | Wording for a day with no measured span is inexact |
| Developer gallery | The rough-night example in the component gallery writes a real journal row |
| Large text | At about 3×: session-help labels shorten, Edit profile's Save and My sources' status wrap, Lift graphs truncate, and a word splits in Your data |

Changing naps, sleep history or calories changes outputs, so each needs an algorithm version bump.

## Uncalled code a fork could remove

`pedometer`, `livePedometer`, `calcSteps`, `StepCalibration` and `cardiacCoherence` in
`packages/analytics`; the `imported_workout` and `imported_measurement` tables; `BandEntry.notify`;
the component gallery (about 2,600 lines); `DataExportStore.historyDays`, `exportDays` and
`deleteDays`; and the overview, training and recovery values of `ProgressDest`. Keep stored columns
and tables that a backup may contain.

## Dropped

Decided against when the project ended:

- **Splitting the remaining large files.** `db.dart` and `AppState` were split by concern;
  `BleEngine` and `DerivationEngine` stay whole.
- **Multiplying resting calories by 1.2 while awake.**

## Ideas

- **Incline treadmill.** Add the ACSM grade term `0.005 × kg × 1.8 × distance × grade` to step
  calories from timed speed and grade segments; needs a way to log them.
- **Heart rate plus movement** for calories, instead of choosing one per activity.
- **Digestion** by food type rather than only by macro.
- **Validation** against a chest strap (HRV, heart rate) and a sleep study or reference device.
- **Band adapters:** give `BandEntry` a session half (one `run` per band) so gen4 and gen5 stop
  branching in the engine, then connect the generic heart-rate strap, whose decoder exists.
