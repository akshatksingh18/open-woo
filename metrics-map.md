# Metrics map

What the app stores, where each value appears, how it is calculated and when it is withheld.
[docs/architecture.md](docs/architecture.md) describes the code and
[docs/known-limits.md](docs/known-limits.md) lists what is unverified. Where this page and the code
disagree, the code wins.

Versions described here: app `0.9.69+102`, `kAlgoVersion` 104, database schema 50, protocol 1.0.1.

Three rules hold everywhere:

- A missing input gives a missing result ("—" with a reason), never a substitute or a zero.
- Estimates are labelled, and a partial total says "at least" or "≥".
- A measured zero is a value and stays distinct from "not recorded".

## What is stored

### 1. Raw band data (short-lived)

| Store | What it holds | Kept |
|---|---|---|
| `decoded_onehz` | timestamped heart rate, motion and family-specific raw fields; gen4 has no historical step counter and no verified temperature field | about 3 days after a day is fully analysed |
| `decoded_rr` | reported beat intervals (variable coverage; the HRV input) | same as above |
| `raw_archive` | undecodable or unknown-format frames, not a complete raw backup | retained, except old `undecodable_rec_v20` frames thinned to one in 60 |
| `raw_records` | legacy raw-frame store | dropped when the database opens |

The decoded cutoff is normally three days behind the newest committed data, with bounded
protection for unfinished days. Derived results do not recreate pruned sensor observations, so
check what is retained before promising a historical recalculation. Nothing a screen shows depends
on raw data once a day is analysed.

### Sleep inputs

The app reads the band's historical Bluetooth records, not any cloud results.
`packages/protocol/lib/src/records.dart` decodes timestamps, heart rate, beat-to-beat intervals and
a three-axis gravity/motion vector. Historical v12/v24 records carry at most four intervals and R10
records at most eight; a larger declared count emits no beats. Optical fields from unconfirmed
layouts are stored as NULL. The green optical count is decoded but not stored, and the optical
counts are not a continuous PPG waveform. Wear events qualify recording gaps; they are not
sleep-stage labels.

`calendarDays` in `lib/compute/substrate.dart` finds the main sleep ending on the local day through
the single `segmentSleep` path. `cardioStager` stages it in 30-second epochs using movement, heart
rate and RR-derived variability. Asleep time, light/deep/REM, wakes and efficiency all come from
that staging, and unobserved time stays unobserved. Stages are estimates, the light/deep split most
of all; coverage confidence is not a measured accuracy.

`onehz_pipeline.dart` computes nightly HRV as the mean of cleaned five-minute RMSSD windows,
resting HR from the lowest qualifying 30-minute sleep window, and breathing from RR modulation. A
"five-minute" window does not mean five minutes of verified beat coverage.

These are local calculations with no claim of parity with any vendor's models.

**Gen4 field integrity:** `skinTempRaw` is an unverified optical-block quantity, not a
temperature. Temperature-labelled outputs and inputs are gated to verified device families; stored
history stays. SpO2 is refused by the pipeline because red/IR counts are not enough for a
trustworthy oxygen percentage.

### 2. Per-day scalars (`metric_series`, kept forever)

One number per day, driving every trend, baseline and "against your usual" comparison.

| Group | Keys |
|---|---|
| Recovery and heart | `readiness` (recovery score); `rhr`; `rmssd`, `rmssd_whole`, `ln_rmssd`, `sdnn`; `hrv_cv` (within-night `100 * SDNN / meanNN`, not night-to-night variation); `lf_hf`; `prsa_dc` (deceleration capacity); `dip_pct` (how far heart rate falls in sleep); `hrr_bpm`, `hrr_tau_s` (heart-rate recovery after efforts); `hr_ceiling_bpm`; `irregular_rhythm_flag` (a screen, not a diagnosis) |
| Sleep | `tst_min`; `deep_min`, `rem_min`, `light_min` (sum to `tst_min`); `efficiency`; `sol_min`; `awakenings` (observed wake runs of at least five minutes, excluding leading and trailing wake); `longest_sleep_min` (never bridges an unobserved gap); `unobserved_min`; `sleep_onset_sec`, `midsleep_sec`; `nap_min` |
| Breathing and temperature | `resp_rate`; `brv_cv`, `brv_slope`; `skin_temp_z`, `skin_temp_adc`, `skin_temp_coverage_frac`, `skin_temp_settled_frac` (unvalidated on gen4) |
| Load and activity | `strain` (0–21), `trimp`; `calories` (active), `calories_total`; `steps`; `active_min`; `dyn_p90` (movement intensity) |
| Other | `stress` (overnight autonomic stress, 0–100); `worn_min`; `rr_omitted_share` |

Any recording gap in a night makes the shown sleep duration an "at least" bound with the missing
duration stated. `worn_min` counts epoch-minute buckets touched by record runs after bridging gaps
up to 120 s; heart-rate validity does not gate wear. Day segments are `worn`, `charging`,
`off_wrist`, `missing` or `pending`; only WRIST events establish off-wrist time, and coverage stops
at the committed record frontier. The metric CSV omits the legacy `odi_per_hour` and `spo2` rows.

### 3. Per-day bundle (`day_result`, kept forever)

The full analysis of each day, immutable per `(day_id, algo_version)`:

- **Day curves:** `hr_curve` (every minute), `strain_curve`, `activity_curve` (5-minute movement)
  and the daytime HRV timeline.
- **Night:** hypnogram; overnight heart rate, HRV, breathing and skin-temperature lanes; sleep
  window, cycles and wake-ups; nocturnal HR; the breathing-disturbance screen (heart-rate cycling);
  personal baselines (robust centre and spread); the illness watch.
- **Sleep Coach** (cross-day rollup): estimated baseline need plus one quarter of the estimated
  sleep gap, less the applied nap credit, within bounds. `strain_bonus_min` stays 0.
- **RR reporting quality:** `coverage.rr_reporting` stores reported counts, an HR/60 expected
  count, eligible records and the estimated omitted share. It does not gate nightly HRV.
- **Spectra:** Welch segments, respiration sub-windows and REM spectral features need at least 90%
  measured interval coverage and exclude clock re-anchors; no surviving segment means absence.
- **Restlessness map:** five-minute arm-angle cells flag an observed range over 5°; absent
  acceleration is omitted.
- **Cycles:** an unqualified estimate or unavailable stages give no count.

### 4. Training

| Store | What it holds |
|---|---|
| `sessions` | every workout: type, start/end, strain, active calories with `calories_basis`, max HR, time in zones, steps, cadence, device |
| `workout_route`, `workout_split` | GPS route points and per-kilometre splits |
| `session_detail` | what was typed during a workout that no sensor records (laps, pool length, stroke, rounds, poses, score), as JSON by session |
| `baselines` anchors | retained motion answers, active windows and pauses, pending final-save payloads, captured profiles, voice milestones, dated profile and step-goal history |
| `lift_log` | one Lift Log workout as JSON, linked to its session |
| `strength_set`, `exercise_def` | older lifting sets: exercise, weight, reps |
| `workout_suggestions` | auto-detected efforts waiting for confirmation |

### 5. Manual logs

Stored but no longer entered: `journal_metric`/`journal`, `med_*`, `cycle_log`, water,
`lab_result`, `breathing_session`, `imported_measurement`.

### 6. Nutrition

| Store | What it holds |
|---|---|
| `food_entry` | each logged item: date, meal, quantity and unit, kcal, protein, carbs, fat, fibre, food key; `grp` is a sub-heading inside a meal; `logged_at` is the logging time, separate from the eaten time (NULL on older rows) |
| `food_def` | foods stored per 100 units (grams by default, or custom units), typed from a label or cached from a barcode scan; `category` is the user's own label |
| `meal_template` | saved meals: name, usual slot, and foods at fixed quantities |
| profile `*_target` | typed daily targets (`kcal`, `protein`, `carbs`, `fat`, `fibre`) |
| `food_day_count` | frozen calorie goal and manual/automatic counting provenance per closed date |
| `body_weight` | daily aggregate (first reading of the day); backdated or imported rows never price a day |
| `body_weight_reading` | every reading: effective date, measurement time, kg, entered value and unit, source, history-only flag |
| `day_zone`, `zone_change` | observed time-zone timeline and per-day UTC boundaries |
| `body_measure`, `body_photo` | tape sessions; progress photos (files in `body_photos/`, metadata stripped) |

## Where each core metric appears now

Five tabs: **Today · Trends · Food · Train · Progress**. Body lives in Progress, Pushups in Train.

| Metric | Today | Trends | Detail |
|---|---|---|---|
| Recovery | score, verdict, HRV and resting HR | yes | a lead sentence names the biggest mover; each input shows its value, usual range and points from 50. A pinned morning score keeps its original evidence; older pins without it say "Morning breakdown unavailable" |
| Sleep | duration against sleep need | yes | Sleep screen, below |
| Strain | score, with no target until one is calibrated | yes | any day, draggable curve, zones, method |
| All-day heart rate | live bpm, the day's line and range | — | minute chart, stopping at the latest real reading |
| HRV, resting HR | inside Recovery | yes | nightly or daily charts |
| Steps, step calories | value and goal | separate rows | hourly steps by source; kcal trend |
| Maintenance | paired estimates | step calories row | Food → Today and History |
| Breathing rate | — | only when measured on at least half of the last 30 nights | metric detail, Sleep row |
| Skin temperature (legacy) | — | after 7 of 30 nights, verified families only | metric detail, Sleep row |
| Wear time | — | yes | hourly wear with unmeasured gaps |
| Breathing pattern in sleep | — | — | one tap below Sleep |
| Illness watch, findings | card when amber or red | "Noticed" | findings log |
| Naps | — | — | Sleep → Naps |
| Workouts, GPS | Start or Resume | — | Train; a run opens its map, splits, pace/HR/elevation charts, zones and best efforts |
| Food and macros | card | — | Food |
| Weight, measurements, photos | Body row | — | Progress → Body; Food → History for maintenance |

Trends opens on 7 days, with the same Today / 7 days / 30 days / 3 months switch every metric
screen uses.

**Readiness inputs** (`readinessComposite`): HRV 35%, resting HR 25%, last night's total sleep 20%,
breathing 12%, skin temperature 8%. Each is a robust z-score against the last 28 earlier stored
values, excluding imported days and other band families. The score needs at least 14 earlier nights
per input, two usable inputs and half the total weight; weights are renormalised over what is
available. A shortfall of sleep counts in full; a longer night adds at most one deviation. A missing
score stores `readiness_absent_diag`. Scores from before algorithm 91 keep the older four-input
formula.

**What moves it** (`lib/data/recovery_movers.dart`): patterns from logged data (eating after 22:00,
over the calorie goal, protein goal, workouts after 19:00, strain 14+, 10,000+ steps, asleep after
01:00). A pattern needs five mornings with and five without; unknown days count on neither side.

**What changed** uses the latest algorithm break on or before the shown day.

**Steps** come only from the phone's pedometer (`CMPedometer`): the day, hourly graph, step
calories, workouts and runs all go through `resolveDaySteps` in
`lib/data/live_coverage_policy.dart`. Band step rows are stored but not counted, so time the phone
did not measure has no steps. Explicit phone stillness is zero; an unread day is absent.

**Step-calorie comparison:** comparison points are withheld when measured step coverage is unknown;
a permanent step total does not stand in for missing measured windows.

**Food coverage:** a past day counts automatically when every item has energy and the total reaches
half the calorie target frozen for that date; manual Complete/Incomplete overrides win. Missing
optional macros do not exclude a calorie day, and protein averages need complete protein coverage.
Counts and exclusions are kept per nutrient. The app cannot detect every forgotten food.

**Streaks** (`lib/data/rest_streak.dart`, `lib/compute/streak.dart`): ten active minutes of recorded
exercise or the dated step goal. A missed day is a rest day while there are at most two in any
seven; rest keeps continuity but does not count. Pushups has its own streak.

**Exports:** a workout marked private is left out of the analysis export and CSVs; database and
encrypted backups keep it. The analysis export is a report, not a restore file.

### Computed and stored, but shown on no screen

Stress score, LF/HF, within-night NN-interval CV, deceleration capacity, heart-rate dip, heart-rate
recovery, breathing variability, TRIMP, active minutes, chronotype, social jetlag, sleep
regularity, fitness/fatigue/form, next-morning session cost and the beat-by-beat night data.

## Sleep screen: what each section shows

1. **Total sleep:** time asleep, in bed, bedtime to wake, percent asleep.
2. **Through the night:** stage chart; dragging shows time, stage and available cardiac signals.
3. **Stages:** Deep, REM, Light (minutes and percent, summing to total sleep) and Awake.
4. **Against your usual:** last 28 nights for time asleep, deep sleep, efficiency and onset, plus
   bedtime consistency (spread of the last 14 bedtimes: Steady ≤30 min, Varies ≤60, Irregular),
   from seven nights.
5. **Unusual:** one card, only when something stood out.
6. **Overnight signals:** heart rate, HRV, skin temperature, and breathing when measured.
7. **Naps:** always reachable; log, reject or restore. Corrections update lists and the timeline at
   once and the coach rebuilds in the background.
8. **Fix sleep times**, and the across-nights breathing pattern.

Manual corrections preserve the original result, override, series and pin in a recovery ledger
before changing current output. A rejected or unresolved night is unknown, not zero, and stale
values do not enter baselines. Imports pass their `sleepSource`, so imported sleep is not treated as
band-measured sleep.

Target bedtime, sleep need and debt are computed but not shown.

## How calories are estimated

**Daily maintenance** is a conservative budgeting estimate:
maintenance = BMR + step calories (steps outside runs) + running (Method 1) + digestion of logged
food.

- **BMR:** Mifflin–St Jeor for the whole day: 10 × kg + 6.25 × cm − 5 × age, + 5 for men, − 161
  for women (the midpoint otherwise). `bmrMifflin` in `lib/compute/profile.dart`.
- **Step calories:** 2.74 × steps × kg ÷ 8,368 (the Weyand et al. 2010 form), energy above resting
  only, on the day's steps minus the steps taken during runs. `stepCalories`. The constant is
  metabolic J/kg per stride at economical walking speeds; a stride is two steps and 8,368 is
  2 × 4,184. It is a budget convention, not a universal per-step minimum.
- **Running (Method 1):** 0.005 × kg × (0.17 × metres run + 0.1 × metres walked inside the run +
  0.9 × metres climbed). `runFloorKcal`, `kRunO2PerMeter`. 0.17 (0.85 kcal/kg/km) is a conservative
  calibration below measured level-running means.
  - Running or walking inside a run: GPS speed over ±15 s, 2.0 m/s and up running, below that
    walking, below 0.5 m/s standing (nothing). Without GPS, 140 steps/min and up is running.
    `runMix` / `motionMix` in `lib/gps/run_analysis.dart`.
  - Unverified GPS elevation adds no calories; downhill never subtracts.
  - Run steps come from the shared step resolver over active windows. Paused movement stays daily
    walking. Midnight allocates distance and steps to each local day, and overlapping sessions
    contribute once. Without reliable overlap coverage, the larger of run Method 1 and full walking
    energy is used. A run without distance adds nothing.
  - Walks are never in this row; their steps stay in Steps.
- **Digestion:** per logged entry, the low end of each range: 20% of protein energy (4 kcal/g), 5%
  of carbohydrate (4 kcal/g), 0% of fat, and 5% of kcal the logged macros do not explain when any
  macro is missing; capped at 20% of the entry. `digestionKcal`.
- **Lifts and other workouts are not added.** Strength sessions show as "Lifting (extra, not in
  maintenance)": (MET − 1) × kg × active hours, less the step calories inside their active windows.
  MET: weight training 3.5, general bodyweight 3.0, calisthenics 3.8, powerlifting 5.0, functional
  3.5 (an estimate without a matched Compendium entry). `liftingOn`, `sessionActiveKcal`.
- **The calorie goal never changes by itself.** Maintenance is shown beside it.

The card includes the whole day's BMR plus movement and food recorded so far; it is not burn since
midnight. `DayUpkeep` is the one value shared by Today, Food, History, Weekly, Trends and Steps.

**ACSM comparison:** `0.005 * kg * (0.2 * run_metres + 0.1 * walk_metres + 0.9 * trusted_run_climb
+ 1.8 * trusted_walk_climb)`, resting excluded, with the same BMR, digestion and run ownership. It
qualifies for walking at 50–100 m/min and running above 5 mph; other or unknown speeds keep a
separately labelled Movement estimate. The budget and the comparison stay paired; neither is a
measured total.

**A run's or walk's own calories:**

- Walking: `(2.74 * active_session_steps * weight_kg) / 8368`, labelled From steps.
- Running: the distance equation, labelled From distance.
- Heart rate (analysis only): sex-specific Keytel gross kcal/min (men: (−55.0969 + 0.6309 × HR +
  0.1988 × kg + 0.2017 × age) ÷ 4.184; women: (−20.4022 + 0.4472 × HR − 0.1263 × kg + 0.074 × age)
  ÷ 4.184) minus resting `BMR / 1440` for each measured active minute, floored at zero. Missing
  minutes are not filled. It is never an extra maintenance term.
- Other non-step sessions use the lower of net Keytel and (MET − 1) × kg × h, but heart rate
  competes only at or above 57% of the Tanaka HRmax (`kKeytelMinHrMaxFraction`). Strength sessions
  never use heart rate.
- Every save path stores that one active figure. `sessions.calories_basis` is `active`, `legacy`
  (older rows whose inputs are gone) or NULL (not examined, or an import kept as reported).
- Treadmill, track intervals, sprinting and hurdles count as running.
- Profile and weight are captured per session; dated records anchor past days.

**GPS input:** speed needs a fresh platform speed with a finite nonnegative accuracy and shows the
reported ± uncertainty; position deltas never stand in. Non-finite or out-of-range coordinates are
rejected before they change state. Pausing freezes duration, distance, HR, zones and session steps
while daily steps continue.

**Maintenance from food and weight:** needs at least eight weigh-ins and fourteen fully covered
food days aligned from the first morning weight (inclusive) to the last (exclusive). It uses a
Theil–Sen slope and 7,700 kcal/kg with a range, and is hidden past ±300 kcal/day; before 42 days the
display range also includes 4,858–7,700 kcal/kg conversion uncertainty. It estimates total
expenditure, so do not add BMR, movement or digestion again.

Apple Health is not used.

## Current layout contracts

[DESIGN.md](DESIGN.md) owns the visual system. These behaviours are covered by tests:

- **Today:** one Recovery headline, sleep/strain/steps/food values, daily actions, recorded heart
  rate (10 minutes, 1 hour, day), maintenance and the week. Pull to refresh reads phone steps first,
  then syncs the band and waits a bounded time for today's calculation.
- **Trends:** grouped metric rows with pins and missing-day counts.
- **Food:** Today / History / Foods. One card with calories left or over in a ring and four macro
  rows; partial balances withhold an exact arc; unlogged nutrients are hatched, not zero. Meals,
  saved meals, portions, barcode scan with review, copy a day in one transaction, and swipe delete
  with Undo that restores the exact stored row.
- **Train:** Run / Walk / Lift / Other, Resume, Pushups, history, streak, strain and running trends.
  Lift Log holds sets, load meanings, previous performance and a rest timer. A finished session and
  its splits commit in one transaction.
- **Progress:** one fixed-week goal check that the exploration period cannot change; Body, strength
  and inputs use rolling periods against equal earlier periods. Goal suggestions are never applied
  by themselves. Body's All/Since-start average uses the whole selected range.
- **Home night:** after a correction, Today withholds the prior night until the new result exists.
- **Settings:** band, profile, alarm, phone steps, notifications, units (weight, distance, height;
  storage stays metric), data, privacy and Status. A refused alarm write shows the failure and keeps
  the previous state.
- **Notifications:** kept 90 days on the phone; every alert kind has its own switch and respects
  quiet hours.
- **Large text:** above 1.3× rows stack labels over intact values; the shared metric components
  never shrink or ellipsize a value.
- **Reads and saves:** a failed read shows Retry and keeps the previous view; a failed save keeps
  the draft.
