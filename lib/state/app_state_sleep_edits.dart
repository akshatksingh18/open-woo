part of 'app_state.dart';

/// Sleep edits: the manual sleep window, confirm and reject of a detected
/// sleep, and the coalesced re-derive passes that override and nap edits
/// trigger, split out of [AppState] by concern.
mixin _SleepEditOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  abstract bool _background;
  DerivationEngine get _derive;
  abstract bool _disposed;
  void _log(String line);
  Profile get _profile;
  abstract bool _resetting;
  abstract LiveWorkoutState? activeWorkout;
  void bumpInsights();
  abstract bool reanalyzing;
  abstract LocalRepository? repo;

  // ── SLEEP OVERRIDE (manual entry + fallback confirm) ────────────────────────

  /// Manual sleep entry (Approach 1): the user gives the in-bed window for [date]
  /// (local YYYY-MM-DD). Stored as the source of truth, then a force re-derive
  /// restages that day FROM the window — even if it was finalized/locked.
  Future<void> setSleepOverride(
    String date,
    DateTime onset,
    DateTime offset, {
    String source = 'manual',
  }) async {
    final onsetSec = onset.millisecondsSinceEpoch ~/ 1000;
    final offsetSec = offset.millisecondsSinceEpoch ~/ 1000;
    if (offsetSec <= onsetSec) return;
    await SleepOverrideStore.acceptCorrection(
      dayId: date,
      onsetTs: onsetSec,
      offsetTs: offsetSec,
      action: source,
    );
    await _reanalyzeForOverride();
  }

  /// Confirm the HR-led fallback's proposal for [date] (Approach 2): accept the
  /// window it already computed, promoting 'auto_fallback' → 'confirmed' so the
  /// prompt stops showing. Reads the current window from the derived day.
  Future<void> confirmSleep(String date) async {
    if (repo == null) return;
    final sleep = await repo!.getDaySleep(date);
    final onset = (sleep['onset_ts'] as num?)?.toInt();
    final offset = (sleep['wake_ts'] as num?)?.toInt();
    if (onset == null || offset == null || offset <= onset) return;
    await SleepOverrideStore.acceptCorrection(
      dayId: date,
      onsetTs: onset,
      offsetTs: offset,
      action: 'confirmed',
    );
    await _reanalyzeForOverride();
  }

  /// Reject a day's detected main sleep entirely — "this was not sleep at
  /// all", the missing counterpart to [confirmSleep] (naps already have this
  /// via `sleep_nap` source='rejected'; main-sleep sessions didn't — edge#248).
  /// Same table, same force-re-derive; `source: 'rejected'` tells
  /// `calendarDays` (substrate.dart) to skip staging this window rather than
  /// force it, so the day re-derives with no main sleep at all. Reversible
  /// the same way as any other override: [clearSleepOverride].
  Future<void> rejectSleep(String date) async {
    if (repo == null) return;
    final sleep = await repo!.getDaySleep(date);
    final onset = (sleep['onset_ts'] as num?)?.toInt();
    final offset = (sleep['wake_ts'] as num?)?.toInt();
    // The rejected window is stored for the record, same as a rejected nap —
    // it is never read back once source is 'rejected' (staging is skipped
    // outright), so an absent detected window falls back to a harmless
    // same-day placeholder rather than blocking the rejection.
    final fallback = DateTime.parse(date).millisecondsSinceEpoch ~/ 1000;
    await SleepOverrideStore.acceptCorrection(
      dayId: date,
      onsetTs: onset ?? fallback,
      offsetTs: offset ?? (fallback + 1),
      action: 'rejected',
    );
    await _reanalyzeForOverride();
  }

  /// Remove a manual/confirmed override for [date] — revert to auto/fallback.
  Future<void> clearSleepOverride(String date) async {
    await SleepOverrideStore.acceptCorrection(dayId: date, action: 'clear');
    await _reanalyzeForOverride();
  }

  /// Force-derive after a sleep-override change so the affected day restages from
  /// the user's window (the engine force-includes override days even if locked).
  bool _overrideRederivePending = false;
  Future<void>? _overridePass;

  Future<void> _reanalyzeForOverride() {
    if (_disposed || _resetting) return Future.value();
    _overrideRederivePending = true;
    return _overridePass ??= _drainOverrides().whenComplete(
      () => _overridePass = null,
    );
  }

  Future<void> _drainOverrides() async {
    while (_overrideRederivePending && !_disposed && !_resetting) {
      // Like nap edits, retain accepted input behind every real engine owner.
      // A second edit during our pass requests another pass from latest storage.
      while (reanalyzing || _derive.running) {
        if (_disposed || _resetting || _background) return;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (_disposed || _resetting || _background) return;
      _overrideRederivePending = false;
      reanalyzing = true;
      notifyListeners();
      try {
        // The wait above found the engine idle with no await since, so the
        // pass is ours.
        await _derive.run(_profile, force: true);
        if (_disposed || _resetting) return;
        await ComputeFreshnessStore.refresh();
        if (_disposed || _resetting) return;
        bumpInsights();
      } on DeriveCancelled catch (e) {
        // Durable input survives cancellation; foreground resumes it as before.
        if (!_disposed && !_resetting) _overrideRederivePending = true;
        _log('[derive] sleep-override re-derive deferred: $e');
        return;
      } catch (e) {
        _log('[derive] sleep-override re-derive failed: $e');
        return;
      } finally {
        reanalyzing = false;
        notifyListeners();
      }
    }
  }

  /// Re-derive after a nap edit. Same machinery as a sleep-override change —
  /// nap minutes feed sleep coaching, so an edit is a recompute
  /// rather than a redraw, and the engine force-includes nap-edit days even
  /// when they are finalized.
  bool napRebuilding = false;
  String? napRebuildMessage;
  final Set<String> _napDays = {};
  Future<void>? _napPass;

  Future<void> reanalyzeForNapEdit([String? day]) {
    if (day != null) _napDays.add(day);
    // The correction is already durable. All visible nap lists can read it now.
    bumpInsights();
    return _napPass ??= _drainNapEdits().whenComplete(() => _napPass = null);
  }

  Future<void> _drainNapEdits() async {
    napRebuilding = true;
    napRebuildMessage =
        'Nap saved. Updating sleep calculations in the background…';
    notifyListeners();
    try {
      _napDays.addAll(await SleepNapStore.pendingDays());
      while (_napDays.isNotEmpty && !_disposed) {
        // A sync/override already owns the process-wide engine lock. Keep this
        // edit queued instead of silently losing it, including a rapid undo.
        while (!_disposed &&
            (_derive.running || reanalyzing || activeWorkout != null)) {
          napRebuildMessage = activeWorkout != null
              ? 'Nap saved. Sleep calculations will update after this workout.'
              : 'Nap saved. Waiting for the current calculation to finish…';
          notifyListeners();
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        if (_disposed) return;
        final days = Set<String>.of(_napDays);
        _napDays.clear();
        final stamps = {
          for (final d in days)
            d: (await MetricSeriesStore.baseline(
              'nap_dirty:$d',
            ))?['payload_json'],
        };
        reanalyzing = true;
        notifyListeners();
        try {
          // Sleep coaching consumes retained day results plus current nap
          // corrections. No full sensor restaging, even after raw was pruned.
          final result = await _derive.rebuildCrossDay(_profile);
          if (result == 'busy') {
            _napDays.addAll(days);
            continue;
          }
          if (result == 'failed') {
            throw StateError('Nap calculation failed');
          }
          await ComputeFreshnessStore.refresh();
          final db = await LocalDb.instance;
          for (final d in days) {
            await db.delete(
              'baselines',
              where: 'key = ? AND payload_json = ?',
              whereArgs: ['nap_dirty:$d', stamps[d]],
            );
          }
          bumpInsights();
        } finally {
          reanalyzing = false;
          notifyListeners();
        }
        _napDays.addAll(await SleepNapStore.pendingDays());
      }
      napRebuildMessage = null;
    } catch (e) {
      napRebuildMessage =
          'Your nap edit is saved. Sleep calculations could not update. Sync and retry.';
      _log('[derive] nap edit: $e');
      rethrow;
    } finally {
      napRebuilding = false;
      notifyListeners();
    }
  }
}
