# Contributing

This repository is finished and unmaintained, so a fork is usually the better home for new work.
These are the rules the code was built on; keep them in your fork and the tests will keep helping
you. [docs/architecture.md](docs/architecture.md) explains how the parts fit.

## Workflow

1. Use the Flutter version pinned in `.github/workflows/test.yml`.
2. Run the tests beside what you change, for example `flutter test test/data/lift_log_test.dart`.
3. Run `dart format lib test tool` and `flutter analyze`. CI fails on formatting drift and on any
   analyzer finding, infos included.
4. Run `python tool/personal_ios.py check` and `python tool/algorithm_contract.py`.
5. Push or open a pull request. `test.yml` runs the whole suite, both package suites and coverage.

A behaviour change comes with a test that fails without it. Keep existing assertions unless the
behaviour they pin is deliberately removed.

## Data integrity

1. **Commit before ACK.** Decoded rows and the cursor commit in one transaction before the verbatim
   8-byte HISTORY_END token is echoed, because the band trims its flash on ACK. Never ACK a partial
   chunk and never regenerate the token.
2. **`decoded_onehz` replaces** on `(device_id, ts_ms)`. Evicting a row deletes that counter's
   `decoded_rr` beats in the same batch.
3. **Never fabricate a metric.** Missing, thin or invalid input stays null, `Metric.absent`, "—" or
   a labelled estimate with its reason. Ask of every metric diff: what does this return with no
   input?
4. **Never prune raw or decoded data for a day that is not fully derived.** `raw_archive` holds only
   undecodable frames; it is not a backup.
5. **Migrations are additive, idempotent and cheap:** a sequential `if (oldV < N)` ladder plus
   `_repairOpenSchema`. `PRAGMA journal_mode=WAL` goes through `rawQuery`. Never move a live SQLite
   file without its WAL state.
6. **Reset** runs entirely inside `CalculationStore.resetWith`, with no re-entry and no anchor
   restored after a wipe.

## One source per concern

7. One raw decode point, one sleep segmentation, one readiness, one frame-ingest path (`RecordGate`)
   and one notification emitter (`NotificationCenter.emit`). A second path is the bug.
8. Wire a new decoder or capability into **every** call path. Count the call sites before and after.
9. Day labels are local: `todayLabel()` / `dayLabelOf()`. Epoch timestamps stay absolute. A day is
   not always 86,400 s.
10. Keep effective, eaten, recorded and logged times distinct.

## Runtime safety

11. Heavy analytics never runs on the UI isolate. Use `Isolate.run` and re-arm analytics ambient
    state inside the closure.
12. Headless and background syncs go through `HeadlessSyncGate.tryRun`: skip, never queue.
13. Every flag a change sets is cleared in `finally`, on timeout and on the give-up branch. A late
    result is dropped once a newer owner holds the resource. Mutations bump the revision only after
    commit.
14. No `context` or Provider use after an `await` without a `mounted` check, and none in `dispose`.
15. High-rate live data stays in RAM.
16. Dangerous opcodes (trim, reboot, power cycle, firmware load) are never sent automatically.

Where bugs have clustered: fabricated values, non-idempotent recompute, flags left set after a
failure, work on the UI isolate, duplicate notifications, a capability wired into only some paths,
and day-boundary arithmetic.

## Versions

- Bump `kAlgoVersion` with a changelog entry whenever an analytics **output** changes, including a
  change under `packages/analytics`. Stored results are immutable per version. Then update the
  digests in `packages/algorithm-contract.json`.
- Bump `schemaVersion` only with a new ladder step.
- `version:` in `pubspec.yaml` keeps its `+BUILD` suffix, and every new binary gets a new number.
- The two packages are tracked path dependencies: no floating Git refs, no `pubspec_overrides.yaml`.

## Tests and coverage

Handwritten Dart is kept at 100% line coverage (`tool/coverage_gaps.py` lists every missed line).
All of it runs on GitHub Actions; `workflow_dispatch` on `test.yml` offers:

| Scope | What it does |
|---|---|
| `full` (default) | six cost-balanced shards, then one merged result that requires every shard from the same source |
| `serial-full` | one serial run, the reference when a shard result is in doubt |
| `caller-map` | maps callers of every declaration; it never proves coverage or justifies a removal |

- A score belongs to one exact source tree. Never union hits from another run.
- No exclusions, new skips or fake producers to reach a line. A line that cannot run in production
  is restructured or removed, not hidden.
- Cover missing, refused, retry, disposal and ownership cases, not only success.
- Give date- and time-dependent branches a fixed clock.
- Coverage proves execution, not that a radio, sensor or iOS behaves.

The same run renders every page from synthetic data (the `synthetic-pages` artifact), which is the
quickest way to review a UI change.

## Synthetic data only

Never commit real health data, band captures, recordings, signing files or exports.
`tool/generate_protocol_fixture.py` builds the protocol fixtures: 31 deterministic cases plus named
packets with independently written expectations; CI runs it with `--check`. Set
`BAND_CAPTURE_DIR` to replay your own captures locally; the tests that need them skip
otherwise. Byte fixtures prove decoding, not what a hardware field means.
