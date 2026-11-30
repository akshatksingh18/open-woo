part of 'app_state.dart';

/// The band session: draining history, going live and staying connected, split
/// out of [AppState] by concern.
mixin _SessionOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  abstract bool _background;
  DerivationEngine get _derive;
  DeriveScheduler get _deriveScheduler;
  abstract bool _disposed;
  abstract BandLease? _foregroundLease;
  abstract bool _keepAlive;
  Future<SyncReport> _kickSyncBurst({required bool kickFirst});
  abstract int? _lastRecTs;
  void _log(String line);
  abstract bool _overrideRederivePending;
  Future<void> _reanalyzeForOverride();
  abstract int _reconnectGeneration;
  abstract bool _resetting;
  bool get _runtimeIsIOS;
  void _startBackfillTimer();
  void _startReconnectSupervisor();
  void _stopBackfillTimer();
  void _stopReconnectSupervisor();
  abstract Future<SyncReport>? _syncBurst;
  abstract LiveWorkoutState? activeWorkout;
  void bumpInsights();
  abstract bool busy;
  BleEngine get engine;
  abstract PairedDevice? paired;
  abstract bool phoneStepsEnabled;
  Future<int> syncPhoneSteps({int days = PhonePedometer.routineSyncDays});
  abstract Map<String, dynamic>? user;

  // ── session: drain history, go live, stay connected ──────────────────────────
  Future<void> openSession() async {
    if (_resetting || _disposed) return;
    final generation = _reconnectGeneration;
    await DayZoneStore.check('foreground');
    if (_disposed || _resetting || generation != _reconnectGeneration) return;
    // The app IS in the foreground now, whatever the link is doing.
    // These resets used to sit below the busy/unpaired early return — the only
    // place they ran — so switching away and back during a slow connect left
    // calculation held as "background" for the whole visit.
    final wasBackground = _background;
    _background = false;
    engine.setBackground(false);
    // Back in the foreground with an OS CPU/memory budget again — let the
    // scheduler drain any derive jobs that queued (durably) while backgrounded.
    _deriveScheduler.setBackground(false);
    unawaited(WorkoutClock.retryPending());
    if (_overrideRederivePending) {
      _overrideRederivePending = false;
      unawaited(_reanalyzeForOverride());
    }
    if (busy || paired == null) return;
    final band = paired!;
    bool current() =>
        !_disposed &&
        !_resetting &&
        generation == _reconnectGeneration &&
        paired?.remoteId == band.remoteId;
    BandOwnership.markForegroundIntent(true);
    _log('[OWNERSHIP] foreground intent on (${BandOwnership.debugState})');
    // Returning to the foreground with the connection still alive (kept during
    // background): don't tear it down and reconnect — just reclaim ownership.
    // Coming back after hours (or days) suspended: re-read the phone's steps
    // for whatever day it is NOW.
    if (phoneStepsEnabled) {
      unawaited(syncPhoneSteps());
    }
    if (!current() || busy) return;
    if (wasBackground && engine.isConnected) {
      IosBleRestore.foregroundActive = true;
      await IosBleRestore.setOwnsBand(true, isIOS: _runtimeIsIOS);
      if (!current()) return;
      // iOS can resume with the peripheral still flagged "connected" while its GATT
      // notifications died during suspension — UI shows connected but NO events arrive,
      // and only a kill+reopen (full reconnect) recovers. Trust DATA, not the flag: if a
      // notification arrived recently the link is genuinely live → keep the fast reclaim.
      // Otherwise it's stale → tear it down and fall through to a clean reconnect, which
      // re-subscribes (the only place setNotifyValue runs) and drains the gap.
      if (!isLinkStale(
        engine.sinceLastRx,
        liveStreamArmed: engine.liveEnabled,
        onWrist: engine.linkWristOn,
      )) {
        // Healthy link → fast reclaim. But the fast path skips the band polls the full
        // connect path runs, so the cached battery %/charging/strap-name go stale.
        // Re-poll them in the background so the UI stays current. Non-blocking.
        // (Alarm is NOT re-polled: the readback format is unconfirmed and the local
        // set value is authoritative — see the parked block in ble_engine._onDecoded.)
        unawaited(() async {
          try {
            await engine.getBattery();
            await engine.getStrapName();
          } catch (_) {}
        }());
        // Re-arm the live stream (idempotent) now the foreground UI reads it.
        unawaited(engine.enableLiveStreams());
        // FOREGROUND CATCH-UP: R24 drains on a ~15-min timer while backgrounded,
        // so "last data" can lag up to 15 min behind a healthy link. The user
        // just opened the app — pull the flash backlog now. Floored at 90 s
        // (BackfillTrigger.foreground) so rapid app switching can't hammer the
        // strap. Non-blocking; single-flight via _kickSyncBurst.
        unawaited(foregroundCatchUp());
        _startBackfillTimer();
        return;
      }
      _log(
        'Resume: no BLE data for ${engine.sinceLastRx.inSeconds}s — stale link, reconnecting.',
      );
      await engine.disconnect();
      if (!current()) return;
      // fall through to the full connect → subscribe → drain path below
    }
    _setBusy(true);
    _keepAlive = true;
    // From here on we WANT a link for the life of the process, so the level-
    // triggered supervisor runs from here on too (issue #208).
    _startReconnectSupervisor();
    try {
      // INSIDE the guard, and no `paired!`. This block used to sit BETWEEN
      // _setBusy(true) and the try, force-unwrapping `paired`. The resume path
      // above awaits (setOwnsBand / disconnect), so the user can tap Unpair in
      // that window — `paired!` then threw straight past the finally and `busy`
      // stayed true for the rest of the process, silently no-opping every
      // openSession()/syncNow() ("Sync now" dead until restart).
      if (!current()) {
        _log('Session start aborted — band was unpaired mid-resume.');
        return;
      }
      // iOS: arm CoreBluetooth restoration so the band can relaunch us when terminated.
      // The foreground guard stops a wake from fighting this live session for the band.
      IosBleRestore.foregroundActive = true;
      IosBleRestore.arm(band.remoteId, isIOS: _runtimeIsIOS);
      _log('===== SESSION START =====');
      await _ensureForegroundLease();
      if (!current()) return;
      // connect() now subscribes → SET_CLOCK → INIT, so the historical offload is
      // ALREADY streaming the moment this returns.
      //
      // NOTE on side traffic: info polls (battery/name/high-frequency wake
      // config) and live-stream toggles ride the same link as the historical
      // burst. The per-revision packet accounting counts data-role frames only,
      // so these command exchanges don't perturb the burst packet counts.
      // No message is kept here on purpose: the engine already knows WHY the
      // link is not up (blocker, bond refusal, repair, quarantine…) and says so
      // through `engine.bandStatus`, which every surface renders. A second,
      // staler sentence stored beside it could only disagree with it.
      if (!await engine.connectToRemoteId(
        band.remoteId,
        generationHint: band.generation,
      )) {
        _log('Session start: could not reach the band.');
        return;
      }
      if (!current()) return;
      await engine.getBattery();
      if (!current()) return;
      await engine.getStrapName(); // populate strap name for the Profile UI
      if (!current()) return;
      // Alarm is displayed from the locally-set/persisted value (authoritative);
      // the GET_ALARM readback is parked (unconfirmed format) — see ble_engine.
      // Arm the strap's high-frequency sync window when a wake alarm is near
      // (denser flushes → fresher overnight data ahead of the alarm).
      await _refreshHighFreqWakeWindow();
      if (!current()) return;
      _log('Listening — live streams on, historical burst runs concurrently.');
      // Enable live streams PROMPTLY, then let the historical burst run
      // CONCURRENTLY (unawaited, single-flight via _kickSyncBurst). History and
      // live records already share the one data subscription, so there is no
      // protocol reason to serialize them — and blocking openSession on the
      // burst pinned the UI "busy" for up to 20 sessions × 180 s (during
      // continuous listening, trickled records kept resetting the 60 s
      // no-progress timer, so bursts ran long). The drain's correctness is
      // untouched: commit-before-ACK and the HISTORY_COMPLETE bookkeeping all
      // live inside the engine regardless of who awaits the report.
      await engine.enableLiveStreams();
      if (!current()) return;
      unawaited(
        _kickSyncBurst(kickFirst: false)
            .then((report) async {
              if (!current()) return;
              _log(
                'Backlog drained: ${report.records} records in ${report.batches} '
                'batches (${report.complete ? "complete" : "stopped early"}).',
              );
              // Re-evaluate the high-frequency wake window now the backlog landed.
              await _refreshHighFreqWakeWindow();
              if (!current()) return;
              // The whole backlog landed → heavy foreground finalize (full sleep
              // staging + 24-h spectra over every stale day).
              _deriveScheduler.requestHeavy();
              notifyListeners();
            })
            .catchError((Object e) {
              _log('Background sync burst failed: $e');
            }),
      );
      _startBackfillTimer();
    } catch (e) {
      _log('Session start failed: $e');
    } finally {
      if (!engine.isConnected || !_keepAlive) {
        _stopBackfillTimer();
        BandOwnership.markForegroundIntent(false);
        _log('[OWNERSHIP] foreground intent off (${BandOwnership.debugState})');
        _releaseForegroundLease();
      }
      _setBusy(false);
    }
  }

  /// Pull anything the band flashed that we don't have yet, over the CURRENT
  /// connection (no reconnect, no teardown). Used when a workout ends so a session
  /// that rode the live feed still gets its window backfilled from flash.
  Future<void> forceResync() async {
    if (_resetting || _disposed) return;
    if (!engine.isConnected) return;
    final generation = _reconnectGeneration;
    bool current() =>
        !_disposed && !_resetting && generation == _reconnectGeneration;
    try {
      // Wait out any burst already in flight (it's pulling the same flash), then
      // re-trigger a fresh offload over the live connection (no reconnect) and
      // wait for it to fully hand over. Live streams stay on; no mode change.
      while (_syncBurst != null) {
        await _syncBurst;
        if (!current()) return;
      }
      if (!current() || !engine.isConnected) return;
      await _kickSyncBurst(kickFirst: true);
      if (!current()) return;
      notifyListeners();
      // A just-finished workout window landed from flash → derive it (light).
      _deriveScheduler.markStoredData();
    } catch (e) {
      _log('Resync failed: $e');
    }
  }

  /// Foreground/BG-wake catch-up: pull the flash backlog over the CURRENT
  /// connection, floored at 90 s by [BackfillTrigger.foreground] so rapid app
  /// switching (or repeated OS wakes) can't hammer the strap. No-ops when
  /// disconnected, when a burst is already in flight, or when floored.
  ///
  /// This is the ONE call site an iOS BGAppRefreshTask/BGProcessingTask wake
  /// reaches when it fires while the foreground session still "owns" the band
  /// (`IosBgTask.foregroundPull = foregroundCatchUp`, wired below) — i.e. the
  /// zombie-link scenario `openSession` already guards against (see the
  /// comment there) can ALSO surface here, except this call site never gets a
  /// user-triggered resume to notice it. Apply the same `isLinkStale` bar: if
  /// the flag says connected but nothing has actually arrived recently, don't
  /// trust it — force a real teardown, which flows through `_onEngineState`'s
  /// disconnect branch and re-arms the OS-level (iOS restore central)
  /// recovery + the in-process reconnect loop exactly like a genuine link
  /// drop would. Without this, a zombie link that dies while the foreground
  /// app is backgrounded is invisible to every independent OS wake path —
  /// which is the bug this guards against ("strap disconnects and never
  /// tries to reconnect").
  Future<void> foregroundCatchUp() async {
    if (_disposed || _resetting) return;
    final generation = _reconnectGeneration;
    bool current() =>
        !_disposed && !_resetting && generation == _reconnectGeneration;
    await DayZoneStore.check('sync');
    if (!current() || !engine.isConnected) return;
    if (isLinkStale(
      engine.sinceLastRx,
      liveStreamArmed: engine.liveEnabled,
      onWrist: engine.linkWristOn,
    )) {
      _log(
        'Foreground catch-up: no BLE data for ${engine.sinceLastRx.inSeconds}s '
        '— zombie link, forcing reconnect instead of a stale-link pull.',
      );
      await engine.disconnect();
      return;
    }
    if (_syncBurst != null) return; // a burst is already pulling the same flash
    try {
      // The engine applies the 90 s foreground floor and (if allowed) re-arms
      // the drain + sends SEND_HISTORICAL_DATA itself — so join the offload
      // WITHOUT re-kicking (kickFirst: false).
      if (!await engine.requestForegroundSync()) return;
      if (!current()) return;
      final report = await _kickSyncBurst(kickFirst: false);
      if (!current()) return;
      if (report.records > 0) {
        _deriveScheduler.markStoredData();
        notifyListeners();
      }
      _log('Foreground catch-up: ${report.records} records pulled.');
    } catch (e) {
      _log('Foreground catch-up sync failed: $e');
    }
  }

  Future<void> syncNow() => openSession();

  Future<void> _refreshHighFreqWakeWindow() async {
    if (_disposed || _resetting || !engine.isConnected) return;
    final generation = _reconnectGeneration;
    bool current() =>
        !_disposed &&
        !_resetting &&
        engine.isConnected &&
        generation == _reconnectGeneration;
    try {
      final plan = await HighFreqWakeWindow.planNow();
      if (!current()) return;
      await engine.applyHighFreqWakeWindow(
        enabled: plan.shouldEnable,
        targetWake: plan.targetWake,
        duration: HighFreqWakeWindow.lease,
        intervalSeconds: 61, // gen5 rejects <= 60

        reason: plan.source,
      );
      if (!current()) return;
      _log(
        '[SYNC] HighFreq wake window: source=${plan.source} '
        'samples=${plan.sampleCount} enabled=${plan.shouldEnable} '
        'target=${plan.targetWake?.toIso8601String()}',
      );
    } catch (e) {
      _log('[SYNC] HighFreq wake window skipped: $e');
    }
  }

  Future<void> endSession() async {
    _keepAlive = false;
    BandOwnership.markForegroundIntent(false);
    _log('[OWNERSHIP] endSession intent off (${BandOwnership.debugState})');
    _stopBackfillTimer();
    _stopReconnectSupervisor();
    await engine.disconnect();
    _releaseForegroundLease();
  }

  Future<void> _ensureForegroundLease() async {
    if (_foregroundLease != null) return;
    final generation = _reconnectGeneration;
    final lease = await BandOwnership.acquireForeground();
    if (_disposed || !_keepAlive || generation != _reconnectGeneration) {
      // A newer session may already have adopted the shared foreground token.
      // Retire only an acquisition nobody current owns.
      if (_foregroundLease?.token != lease.token) BandOwnership.release(lease);
      return;
    }
    _foregroundLease = lease;
    _log(
      '[OWNERSHIP] acquired foreground lease=${lease.token} '
      '(${BandOwnership.debugState})',
    );
  }

  void _releaseForegroundLease() {
    final lease = _foregroundLease;
    if (lease == null) return;
    _log(
      '[OWNERSHIP] releasing foreground lease=${lease.token} '
      '(${BandOwnership.debugState})',
    );
    BandOwnership.release(lease);
    _foregroundLease = null;
  }

  final SyncActivityWindow _syncActivity = SyncActivityWindow();

  /// Fires once when the activity window closes. `syncingNow` decays on
  /// wall-clock time, and nothing else necessarily notifies at that moment — a
  /// band that goes quiet after its last batch would leave the indicator lit
  /// until some unrelated state change happened along.
  Timer? _syncQuietTimer;

  /// Band data is arriving right now. Deliberately narrow: it is not "connected"
  /// and not "we would like to sync" — it is only true while records are
  /// actually landing, so a quiet indicator means a quiet link rather than a
  /// broken one.
  ///
  /// From TestFlight: "don't get to know if syncing is happening or not".
  bool get syncingNow =>
      _syncActivity.isActive(DateTime.now().millisecondsSinceEpoch);

  /// A derive job is running RIGHT NOW — the backlog just landed and the
  /// pipeline is computing what it means. Surfaced so a screen sitting on
  /// "nothing yet" can say it is being worked on rather than looking dead.
  /// Thin reads of [_deriveScheduler]'s own state; `onChanged: notifyListeners`
  /// already ticks on every transition, so nothing new to wire.
  bool get deriving => _deriveScheduler.running;
  bool insightsRebuilding = false;
  String? insightsRebuildMessage;
  Future<void> rebuildInsights() async {
    if (insightsRebuilding) return;
    if (activeWorkout != null) {
      insightsRebuildMessage =
          'Finish the workout to rebuild insights. Daily steps and maintenance still update.';
      notifyListeners();
      return;
    }
    insightsRebuilding = true;
    insightsRebuildMessage = null;
    notifyListeners();
    try {
      final result = await _derive.rebuildCrossDay(Profile.fromMap(user));
      insightsRebuildMessage = switch (result) {
        'ready' =>
          'Insights updated. Individual metrics may still need more measured nights.',
        'busy' =>
          'Calculations are already running. Try again when they finish.',
        'needs_history' =>
          'At least 3 usable days are needed for the rollup. Some metrics need more.',
        _ =>
          'Insights could not rebuild. Your saved measurements are intact; retry.',
      };
      bumpInsights();
    } catch (_) {
      insightsRebuildMessage = 'Insights could not rebuild. Please retry.';
    } finally {
      insightsRebuilding = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// A job is queued behind its settle window (the offload/workout just
  /// ended) — about to run, not running yet. Kept distinct from [deriving]
  /// only because a caller may want to say "about to" rather than "is".
  bool get derivePending =>
      _deriveScheduler.pendingLight || _deriveScheduler.pendingHeavy;

  /// Records reached durable storage. Called from the durable-write callback —
  /// NOT inferred from a sync burst finishing, because `_onDataStored` has
  /// already advanced the frontier by then, so the burst's own "did the
  /// frontier move" test is false exactly when data has just landed.
  void _markSyncActivity() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _syncActivity.mark(now);
    _syncQuietTimer?.cancel();
    _syncQuietTimer = Timer(Duration(milliseconds: _syncActivity.windowMs), () {
      _syncQuietTimer = null;
      notifyListeners();
    });
  }

  /// REAL device timestamp of the newest record we hold (the band's own clock),
  /// NOT when the BLE frame arrived. This is what "last data: …" displays — a
  /// flash backfill arrives "now" but carries hours-old records. `null` until any
  /// record exists.
  DateTime? get lastRecordAt => _lastRecTs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(_lastRecTs! * 1000);

  void _setBusy(bool b) {
    busy = b;
    notifyListeners();
  }

  // The unused spot-check state machine and repository adapter are removed.
  // The retained live-consumer paths below own active streams.
}
