# Open-Woo

An independent iPhone app that works with the WHOOP 4.0 band, without a subscription, an account or
a server. It reads the band over Bluetooth, stores everything in SQLite on the phone and computes recovery,
sleep, strain, HRV and training numbers there. Food, lifting, runs, weight and progress photos live
in the same app.

> **Status: finished and unmaintained.** The author moved to a different app and no longer develops
> this one. The code builds, its tests pass and it is MIT licensed, so it is a starting point for
> your own version. Issues and pull requests may not get an answer.

Open-Woo is not made by, affiliated with or endorsed by WHOOP, Inc. WHOOP is a trademark of its
owner and is used here only to say which hardware the app works with. The app contains no WHOOP
software, artwork or scoring models: every score is its own estimate. It is not a medical device.

| Today | Recovery | Trends |
|---|---|---|
| ![Today tab](docs/images/today.png) | ![Recovery screen](docs/images/recovery.png) | ![Trends tab](docs/images/trends.png) |

| Food | Train | Progress |
|---|---|---|
| ![Food tab](docs/images/food.png) | ![Train tab](docs/images/train.png) | ![Progress tab](docs/images/progress.png) |

All screenshots are rendered by the test suite from synthetic data.

## What it does

- **Today:** recovery with what moved it, sleep, strain, live and recorded heart rate, steps,
  calories eaten and a maintenance estimate.
- **Trends:** one row per metric over a day, 7 days, 30 days or 3 months, with missing days shown as
  gaps.
- **Sleep:** estimated stages, overnight heart rate and HRV, naps, and corrections that keep the
  original result.
- **Food:** a meal diary, your own foods and saved meals, barcode lookup, calorie and macro goals.
- **Train:** GPS runs and walks with splits, charts, voice cues and personal bests; a lifting log
  with a rest timer; pushups; a streak with rest days.
- **Progress:** weight, measurements, photos, strength history and a weekly goal check.
- **Your data:** spreadsheets, an encrypted backup with a passphrase, restore, and import.

Steps come from the iPhone, not the band, and Apple Health is not used.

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
