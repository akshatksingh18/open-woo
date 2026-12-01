<p align="center">
  <img src="docs/images/banner.png" alt="Open-Woo: recovery, sleep and strain, computed on your iPhone. No account, no subscription, no server. Three app screens: Sleep, Today and Trends.">
</p>

<h1 align="center">Open-Woo</h1>

<p align="center">
  An independent iPhone app that works with the WHOOP 4.0 band.
</p>

<p align="center">
  <a href="https://github.com/akshatksingh18/open-woo/actions/workflows/test.yml"><img src="https://github.com/akshatksingh18/open-woo/actions/workflows/test.yml/badge.svg?branch=main" alt="Test status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/licence-MIT-204a3c" alt="MIT licence"></a>
  <img src="https://img.shields.io/badge/iOS-15%2B-204a3c" alt="iOS 15 or later">
  <img src="https://img.shields.io/badge/Flutter-3.41.6-204a3c" alt="Flutter 3.41.6">
  <img src="https://img.shields.io/badge/status-unmaintained-8a5a2b" alt="Status: unmaintained">
</p>

<p align="center">
  <a href="#what-it-does">What it does</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#supported-bands">Supported bands</a> ·
  <a href="#build-it">Build it</a> ·
  <a href="#find-your-way-around">Docs</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#credits-and-licence">Credits</a>
</p>

Open-Woo needs no subscription, account or server. It reads the band over Bluetooth, stores
everything in SQLite on the phone and computes recovery, sleep, strain, HRV and training numbers
there. Food, lifting, runs, weight and progress photos live in the same app.

> **Status: finished and unmaintained.** The author moved to a different app and no longer develops
> this one. The code builds, its tests pass and it is MIT licensed, so it is a starting point for
> your own version. Issues and pull requests may not get an answer.

Open-Woo is not made by, affiliated with or endorsed by WHOOP, Inc. WHOOP is a trademark of its
owner and is used here only to say which hardware the app works with. The app contains no WHOOP
software, artwork or scoring models: every score is its own estimate. It is not a medical device.

## What it does

### Know how you recovered

<table>
  <tr>
    <th width="33%">Today</th>
    <th width="33%">Recovery</th>
    <th width="33%">Sleep</th>
  </tr>
  <tr>
    <td><img src="docs/images/today.png" alt="Today tab: recovery 74, sleep, strain, food, protein and steps"></td>
    <td><img src="docs/images/recovery.png" alt="Recovery screen: a score of 31 and how HRV, resting heart rate, sleep and breathing moved it"></td>
    <td><img src="docs/images/sleep.png" alt="Sleep screen: 7 hours 23 minutes with a chart of the sleep stages through the night"></td>
  </tr>
</table>

- **Today:** recovery, sleep, strain, live and recorded heart rate, steps, calories eaten and a
  maintenance estimate.
- **Recovery:** the score, and what moved it compared with your own usual range.
- **Sleep:** estimated stages, overnight heart rate and HRV, naps, and corrections that keep the
  original result.

### See where you are heading

<table>
  <tr>
    <th width="33%">Trends</th>
    <th width="33%">Heart-rate zones</th>
    <th width="33%">Strength</th>
  </tr>
  <tr>
    <td><img src="docs/images/trends.png" alt="Trends tab: 30 days of recovery, sleep, HRV, resting heart rate and breathing rate"></td>
    <td><img src="docs/images/zones.png" alt="Heart-rate zones screen: five zones and the minutes spent in each over 28 days"></td>
    <td><img src="docs/images/strength.png" alt="Strength screen: the best set for each exercise and recent milestones"></td>
  </tr>
</table>

- **Trends:** one row per metric over a day, 7 days, 30 days or 3 months, with missing days shown as
  gaps.
- **Heart-rate zones:** built from your own measured resting and highest heart rate.
- **Strength:** each exercise compared only with earlier sets on the same setup.

### Eat, train and track progress

<table>
  <tr>
    <th width="33%">Food</th>
    <th width="33%">Train</th>
    <th width="33%">Progress</th>
  </tr>
  <tr>
    <td><img src="docs/images/food.png" alt="Food tab: calories left, macros and meals for the day"></td>
    <td><img src="docs/images/train.png" alt="Train tab: buttons to start a run, walk, lift or other workout, and recent sessions"></td>
    <td><img src="docs/images/progress.png" alt="Progress tab: the recomposition check and body entries"></td>
  </tr>
</table>

- **Food:** a meal diary, your own foods and saved meals, barcode lookup, calorie and macro goals.
- **Train:** GPS runs and walks with splits, charts, voice cues and personal bests; a lifting log
  with a rest timer; pushups; a streak with rest days.
- **Progress:** weight, measurements, photos, strength history and a weekly goal check.

### Keep your data

Export spreadsheets, make an encrypted backup with a passphrase, restore it, or
import a backup, a journal CSV, a raw sensor export or a vendor CSV. A day the band already measured
is never overwritten.

Steps come from the iPhone, not the band, and Apple Health is not used. All screenshots are rendered
by the test suite from synthetic data.

## How it works

```mermaid
flowchart LR
    band(["Band"]) -- "Bluetooth" --> ble["Read and decode"]
    ble --> db[("SQLite<br/>on the phone")]
    ble -- "live heart rate" --> ui
    phone(["iPhone steps,<br/>GPS"]) --> db
    you(["Your food, lifts,<br/>weight"]) --> db
    db --> calc["Calculate scores"]
    calc --> results[("Daily results")]
    results --> ui["Screens"]
```

1. **Read:** the app drains the band's stored history and decodes it. The band may clear a chunk only
   after the phone has saved it.
2. **Store:** readings, steps, routes, food and workouts all go into one database on the phone.
3. **Calculate:** each day becomes a set of results. The methods are plain Dart, documented and
   testable without a band.
4. **Show:** screens only read saved results. A missing value is shown as missing, never as zero.

[docs/architecture.md](docs/architecture.md) maps each step to its source folder.

## Supported bands

| Band | State |
|---|---|
| WHOOP 4.0 ("Band 4.0" or gen4 in the app and code) | What the app was built and used with |
| WHOOP 5.0 / MG ("Band 5.0", gen5) | Decoders and a connection path exist; never confirmed on a real band |
| Generic Bluetooth heart-rate strap, Oura | Decoder code only; not offered when you add a band |

**Real band behaviour can no longer be tested here.** Pairing, background sync, range loss and
firmware changes were only ever checked by hand. The automated tests use synthetic data and prove
the decoding and calculations, not the radio. The band's official app must be fully closed while
this app connects, because only one app can hold the band.

## Build it

You need an iPhone on iOS 15 or later and a free Apple account. A Mac is optional.

```mermaid
flowchart LR
    fork["1. Fork<br/>this repository"] --> run["2. Run the build<br/>on GitHub Actions"]
    run --> ipa["Download the<br/>unsigned IPA"]
    ipa --> sign["3. Sign it with<br/>your Apple ID"]
    sign --> install["Install it on<br/>your iPhone"]
```

1. **Fork this repository** and keep the fork public (the macOS build job skips private repositories
   to avoid charges). Enable Actions on the fork.
2. **Build an unsigned IPA:** Actions → *personal iPhone sideload* → *Run workflow*. It takes about
   ten minutes and uploads an artifact named `open-woo-personal-iphone`.
3. **Sign and install it** with your own Apple ID.

The details, including building in Xcode and changing the bundle ID and team, are in
[Build the app](guides/IOS_INSTALLATION.md) and
[Sign, install and keep your data](guides/IOS_SIDELOAD.md).

To work on the code, install the Flutter version pinned in
[`.github/workflows/test.yml`](.github/workflows/test.yml) (3.41.6), then:

```sh
flutter pub get
flutter analyze
flutter test test/compute        # any folder or file; the full suite is slow, so CI runs it
```

Building the app itself needs macOS and Xcode; the tests run on any platform.

## Find your way around

| Read | For |
|---|---|
| [docs/architecture.md](docs/architecture.md) | how data moves, what each folder owns, where to change what |
| [CONTRIBUTING.md](CONTRIBUTING.md) | the rules a change must keep, and how to test it |
| [metrics-map.md](metrics-map.md) | every metric: where it is stored and shown, and how it is calculated |
| [DESIGN.md](DESIGN.md), [lib/ui2/README.md](lib/ui2/README.md) | the visual system and its components |
| [docs/known-limits.md](docs/known-limits.md) | what is unverified, known issues and ideas nobody built |
| [packages/protocol](packages/protocol/README.md) | the Bluetooth protocol in pure Dart |
| [packages/analytics](packages/analytics/README.md), [ALGORITHMS.md](packages/analytics/ALGORITHMS.md) | the metric methods in pure Dart |
| [guides/BUZZ_MEANINGS.md](guides/BUZZ_MEANINGS.md) | what the band's vibrations mean |

## Privacy

Everything is stored and calculated on the phone. There is no account, telemetry or backend. Two
optional features use the network: a barcode lookup sends the barcode to Open Food Facts, and a run
map asks Apple Maps for that area. Automatic backups stay inside the app and are deleted with it,
so export an encrypted backup and copy it off the phone.

## Credits and licence

This project is built on **[OpenStrap](https://github.com/OpenStrap)**. The app started from
[OpenStrap/edge](https://github.com/OpenStrap/edge), and `packages/protocol` and
`packages/analytics` from [OpenStrap/protocol](https://github.com/OpenStrap/protocol) and
[OpenStrap/analytics](https://github.com/OpenStrap/analytics). Reverse engineering the band, the
first decoders and many of the metric methods are their work. All of it was taken while those
projects were MIT licensed. OpenStrap has since moved to AGPL-3.0, so newer upstream code cannot be
copied in here under MIT.

MIT: see [LICENSE](LICENSE), and the package copies in
[packages/protocol/LICENSE](packages/protocol/LICENSE) and
[packages/analytics/LICENSE](packages/analytics/LICENSE). Keep both copyright lines, including
"Copyright (c) 2026 OpenStrap", in any copy. The Barlow Condensed and Manrope fonts are under the
SIL Open Font License, included beside them. Barcode results come from
[Open Food Facts](https://world.openfoodfacts.org) (ODbL).
