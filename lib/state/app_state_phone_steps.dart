part of 'app_state.dart';

/// The phone pedometer (the fallback step tier and the only 24/7 one) with the
/// pull-to-refresh and foreground refresh that read it, split out of [AppState]
/// by concern.
mixin _PhoneStepsOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  DerivationEngine get _derive;
  DeriveScheduler get _deriveScheduler;
  void _log(String line);
  Future<void> _reanalyzeForOverride();
  Future<void> _refreshWorkoutMovement({
    bool phoneAlreadySynced = false,
    bool fresh = false,
  });
  abstract bool _resetting;
  abstract RouteTracker? _routeTracker;
  void _startCadence();
  abstract DateTime? _todayDerivedAt;
  abstract LiveWorkoutState? activeWorkout;
  void bumpInsights();
  BleEngine get engine;
  Future<void> foregroundCatchUp();
  Future<void> syncNow();

  // ── phone pedometer — the fallback tier, and the only 24/7 one ────────────
  // Not "the only real source": the strap's 100 Hz counter is measured and
  // ranks above it, but only inside a gait workout, and the gen5 on-chip
  // counter only exists on a gen5. Both are windows; this is the one that
  // covers a whole day.
  final PhonePedometer _phonePedometer = PhonePedometer();
  bool phoneStepsEnabled = false;
  static const String _kPhoneSteps = 'phone_steps';

  /// Ask the OS for this phone's own step SENSOR (user gesture).
  ///
  /// `CMPedometer`, read straight off the device — see [PhonePedometer] for why a pocket beats a wrist here.
  /// It is the FALLBACK tier of the step ladder: our 100 Hz strap counter only
  /// runs inside a gait workout and the gen5 on-chip counter only exists on a
  /// gen5, so with a gen4 and this off a user gets steps for the workout and
  /// nothing for the other twenty-odd hours.
  ///
  /// NOT the health store, and nobody may "restore" that. This used to read
  /// `HealthDataType.STEPS`, which is a multi-writer aggregate any app can
  /// write into (an `HKStatisticsQuery` sum) — so "real pedometer measurements only" was not enforceable
  /// while we read it. The sensor is the one writer we actually want. Nothing
  /// is uploaded and nothing is written back.
  Future<bool> requestPhoneSteps() async {
    final ok = await _phonePedometer.requestPermission();
    // PERSIST BEFORE mutating in-memory state. Setting the field first and
    // then awaiting the write leaves the two disagreeing if the write throws:
    // the toggle reads ON for this run and OFF on the next launch, and the
    // syncs below would bank phone rows the restored state says the user never
    // enabled — rows that then keep overriding the band, since `disablePhone
    // Steps` is the only thing that clears them and the user never sees the
    // toggle on to turn it off.
    await Prefs.saveValues({_kPhoneSteps: ok});
    phoneStepsEnabled = ok;
    _startCadence();
    notifyListeners();
    // The user just asked for this, so pull the full backfill window rather
    // than the cheap routine one — and then RE-DERIVE, symmetric with
    // [disablePhoneSteps]. Banking rows into `live_coverage` changes nothing a
    // screen can see: they all read scalars persisted in `day_result`/
    // `metric_series`, and the only automatic derive is drain-triggered. Grant
    // the permission with the band not connected and, without this, the step
    // tile keeps showing a dash indefinitely — indistinguishable from the
    // feature not working.
    if (ok) {
      unawaited(() async {
        await syncPhoneSteps(days: PhonePedometer.fullSyncDays);
        // The shared helper retains this request behind an existing derive.
        await _reanalyzeForOverride();
      }());
    }
    return ok;
  }

  /// Turn phone steps off and DROP the counts we pulled.
  ///
  /// Leaving the rows behind would keep serving phone-sourced steps from a
  /// source the user just switched off, and the ladder in `resolveDaySteps`
  /// ranks a phone span ABOVE any band span that does not look like gait — so
  /// a stale phone row would go on taking steps off the band indefinitely.
  /// Revoking the OS motion permission is the user's to do in Settings; all we
  /// can do is stop reading and forget what we read.
  ///
  /// Clearing `live_coverage` only changes what FUTURE derives compute — the
  /// screens read scalars persisted in `day_result`/`metric_series`. So this
  /// also re-derives, exactly as `setSleepOverride` does for the equivalent
  /// case; without it the user turns the toggle off and keeps seeing
  /// phone-sourced counts.
  ///
  /// The re-derive is bounded: its scope is days that still hold raw
  /// (`rawRetentionDays`), not the whole history. Older days keep their
  /// phone-sourced value permanently — there is no substrate left to recompute
  /// them from, which is the same limit every other version bump has.
  Future<void> disablePhoneSteps() async {
    // Persist first, for the reason in [requestPhoneSteps].
    await Prefs.saveValues({_kPhoneSteps: false});
    phoneStepsEnabled = false;
    _startCadence();
    phoneStepsLastSyncedDays = null;
    phoneStepsLastTotal = null;
    phoneStepsToday = 0;
    _phoneStepsDay = null;
    try {
      await StepCoverageStore.clearPhone();
    } catch (e) {
      debugPrint('[phone_steps] clear: $e');
    }
    notifyListeners();
    unawaited(_reanalyzeForOverride());
  }

  /// Days successfully read on the last phone-step sync, and the total banked.
  ///
  /// Surfaced in Profile because the failure mode is otherwise INVISIBLE: on
  /// iOS `requestAuthorization` returns true even when the user denies READ
  /// (HealthKit hides read denial by design), so the toggle sits on, every read
  /// comes back empty, and no step count ever appears with nothing to act on.
  int? phoneStepsLastSyncedDays;
  int? phoneStepsLastTotal;

  /// Steps the PHONE has banked for today, mirroring `liveStepsForDay`'s own
  /// source rule (phone wins only when it actually has data).
  ///
  /// No screen reads this today. It fed `todayStepsFromPhone`, the phone-vs-band
  /// precedence gate — deleted with [liveSteps], because no screen ever added a
  /// live band count on top of the day total, so there was never a double-count
  /// for it to arbitrate. The precedence rule that DOES matter is
  /// `LocalDb.liveStepsForDay`'s, which the derivation reads.
  int phoneStepsToday = 0;

  /// Which local day [phoneStepsToday] was read for. The cache is worthless
  /// past midnight, and a process here routinely lives for days (iOS
  /// suspend/resume), so a day-less cache would hold
  /// yesterday's answer through the whole of today.
  String? _phoneStepsDay;

  /// Bring what is on screen up to date with the phone and the band: pull the
  /// phone's steps, then queue a light derive so today's numbers are worked
  /// out again. Runs on every return to the foreground and every
  /// [AppState.foregroundRefreshEvery] while the app is open; the band offload itself
  /// rides `openSession` and the 5-minute backfill timer.
  Future<void> refreshForeground() async {
    if (_resetting) return;
    // Calendar rollover and local edits must refresh even without a band.
    await _routeTracker?.flush();
    bumpInsights();
    if (phoneStepsEnabled) await syncPhoneSteps();
    if (activeWorkout != null) {
      await _refreshWorkoutMovement(phoneAlreadySynced: true, fresh: true);
    }
    await _deriveScheduler.markStoredData();
  }

  /// Pull down to refresh: everything at once, and only then hand back so
  /// the spinner keeps turning until the screen has fresh numbers.
  ///
  /// 1. Read the phone's steps and reload measured counts immediately.
  /// 2. Pull the band's backlog if it is connected (or start reconnecting).
  /// 3. Queue today's derive and wait for it to finish.
  ///
  /// Capped at [AppState.pullRefreshCap]. Returns a short note for the user when
  /// something could not be done ("Band not connected"), else null.
  Future<String?> pullRefresh({
    Duration timeout = AppState.pullRefreshCap,
  }) async {
    try {
      return await _pullRefresh().timeout(timeout);
    } on TimeoutException {
      bumpInsights();
      return 'Refresh is still running. Showing the latest saved data.';
    } catch (e) {
      _log('Pull refresh failed: $e');
      return 'Could not finish refreshing. Please try again.';
    }
  }

  Future<String?> _pullRefresh() async {
    final notes = <String>[];
    // Stage timings go to the log: which part of a slow refresh is slow.
    final clock = Stopwatch()..start();
    String secs() =>
        '${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s';
    await _routeTracker?.flush();
    if (phoneStepsEnabled) {
      if (await syncPhoneSteps(days: 1) == 0) {
        notes.add('Phone steps could not be read. Check This phone → Steps.');
      }
    }
    if (activeWorkout != null) {
      await _refreshWorkoutMovement(phoneAlreadySynced: true, fresh: true);
    }
    // Phone counts are independent of the band and its calculation queue.
    bumpInsights();
    _log('Pull refresh: phone steps done at ${secs()}');
    await _deriveScheduler.markStoredData();
    if (engine.isConnected) {
      try {
        await foregroundCatchUp();
      } catch (e) {
        _log('Pull refresh: band pull failed: $e');
        notes.add('Band sync could not finish.');
      }
    } else {
      notes.add('Band not connected');
      unawaited(syncNow()); // try to reconnect; the screen does not wait on it
    }
    _log('Pull refresh: band pull done at ${secs()}');
    final pulledAt = DateTime.now();
    await _deriveScheduler.markStoredData();
    // Wait for TODAY, not the whole pass: the heavy pass does today first and
    // then three older days and a 43-day cross-day pass (50-67 s in the
    // Log). Today's screens re-read the moment today's row lands
    // (onDayDone), so the rest finishes in the background with the spinner gone.
    while (_deriveScheduler.running ||
        _deriveScheduler.pendingLight ||
        _deriveScheduler.pendingHeavy) {
      final today = _todayDerivedAt;
      if (today != null && !today.isBefore(pulledAt)) break;
      // Today re-reads by itself when its row lands (onDayDone), so a long
      // calculation ends the pull quietly rather than with a message.
      if (DateTime.now().difference(pulledAt) >= AppState.pullTodayWait) break;
      final snap = _deriveScheduler.snapshot();
      // Held work (a live workout, an offload still landing) will not drain
      // on this pull; stop waiting rather than spin to the cap.
      if (snap['workout_active'] == true &&
          snap['workout_hold_expired'] != true) {
        notes.add('Other totals update after the workout ends.');
        break;
      }
      // Backgrounded mid-pull: the calculation resumes on its own when the
      // app is open again, which is all this note ever said — and on screen it
      // read as a broken refresh, so the pull just ends quietly.
      if (snap['background'] == true) break;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (_derive.snapshot()['last_error'] != null) {
      notes.add('Some totals could not be calculated. Please try again.');
    }
    _log('Pull refresh: calculation done at ${secs()}');
    bumpInsights();
    return notes.isEmpty ? null : notes.join(' ');
  }

  Timer? _foregroundRefresh;

  void startForegroundRefresh() {
    _foregroundRefresh ??= Timer.periodic(
      AppState.foregroundRefreshEvery,
      (_) => unawaited(refreshForeground()),
    );
  }

  void stopForegroundRefresh() {
    _foregroundRefresh?.cancel();
    _foregroundRefresh = null;
  }

  Future<void> _refreshPhoneStepsToday() async {
    if (!phoneStepsEnabled) return;
    try {
      final day = todayLabel();
      final n = await StepCoverageStore.phoneStepsForDay(day);
      if (n != phoneStepsToday || day != _phoneStepsDay) {
        phoneStepsToday = n;
        _phoneStepsDay = day;
        notifyListeners();
      }
    } catch (_) {
      /* best-effort — the gate just falls back to showing band live steps */
    }
  }

  /// Pull the last [days] days of phone step counts into `live_coverage`.
  ///
  /// Idempotent (delete-then-insert per day, scoped to the phone source), so
  /// calling it repeatedly — on launch, after a sync, from a background pass —
  /// can never accumulate. Best-effort; never throws.
  Future<int>? _phoneSync;
  Future<int> syncPhoneSteps({int days = PhonePedometer.routineSyncDays}) {
    if (_resetting) return Future.value(0);
    final pending = _phoneSync;
    if (pending != null) return pending;
    final job = _syncPhoneSteps(days: days);
    _phoneSync = job;
    return job.whenComplete(() {
      if (identical(_phoneSync, job)) _phoneSync = null;
    });
  }

  Future<int> _syncPhoneSteps({
    int days = PhonePedometer.routineSyncDays,
  }) async {
    // Never throws: the permission probe, purge and each day's read in
    // syncRecent, and today's refresh, each absorb their own failure.
    final r = await _phonePedometer.syncRecent(days: days);
    phoneStepsLastSyncedDays = r.daysRead;
    phoneStepsLastTotal = r.totalSteps;
    await _refreshPhoneStepsToday();
    if (r.daysRead > 0) bumpInsights();
    notifyListeners();
    return r.daysRead;
  }
}
