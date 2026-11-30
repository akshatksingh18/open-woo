part of 'app_state.dart';

/// Staying in sync: the reconnect supervisor, the reconnect itself and restore
/// wake, the periodic backfill timer and the coalesced sync burst that drains the band until its
/// backlog is gone, split out of [AppState] by concern.
mixin _SyncOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  Future<void> _ensureForegroundLease();
  abstract DateTime? _lastBackgroundHeavyAt;
  bool get _runtimeIsIOS;
  Future<void> _armRecovery();
  abstract DateTime? _attemptStartedAt;
  abstract Timer? _backfillTimer;
  abstract bool _background;
  DeriveScheduler get _deriveScheduler;
  abstract bool _disposed;
  abstract bool _keepAlive;
  abstract int? _lastRecTs;
  abstract DateTime? _lastWakeWindowRefreshAt;
  void _log(String line);
  abstract int _reconnectGeneration;
  abstract Timer? _reconnectSupervisor;
  abstract bool _reconnecting;
  Future<void> _refreshHighFreqWakeWindow();
  abstract bool _resetting;
  Future<bool> _waitUntil(bool Function() check, Duration timeout);
  abstract bool busy;
  BleEngine get engine;
  abstract PairedDevice? paired;

  /// Cadence of the reconnect supervisor. Cheap — the tick reads local flags
  /// and does nothing at all unless the app is paired, wants a link, and does
  /// not have one.
  ///
  /// Deliberately 1 min, not lengthened for battery: this supervisor is what
  /// restarts a dead link (#208), and stretching it trades a few free boolean
  /// reads inside an already-doze-exempt, link-holding process for up to 5
  /// minutes of lost sync after exactly the failure it exists to catch.
  static const Duration _reconnectSupervisorInterval = Duration(minutes: 1);

  /// Start the level-triggered reconnect supervision (issue #208).
  ///
  /// Deliberately NOT tied to connection state: it must keep ticking precisely
  /// when everything else has given up. It is the backstop for the failure the
  /// issue describes — a reconnect loop abandoned by a throw (or wedged on an
  /// await that never returns), after which the app sits at 'disconnected' with
  /// no edge left to re-trigger it.
  /// The reconnect loop's between-attempt wait; a restore wake cuts it short.
  final WakeableDelay _reconnectBackoff = WakeableDelay();

  /// iOS restore wake while this process is alive: the band just became
  /// reachable. Reconnect NOW, inside the wake window, instead of leaving it
  /// to a backoff timer the suspended process may never run.
  ///
  /// Not handled (headless drain instead) when there is no session that wants
  /// the link. If the link does not land in time, the recovery pending connect
  /// is re-armed so the band stays watched — never left idle.
  Future<RestoreWakeOutcome> _onRestoreWake() async {
    if (_disposed || paired == null || !_keepAlive) {
      return RestoreWakeOutcome.notHandled;
    }
    if (engine.isConnected) return RestoreWakeOutcome.connected;
    _log(
      '[RESTORE] wake — band reachable; reconnecting now '
      '(loop running: $_reconnecting, parked: ${_reconnectBackoff.waiting})',
    );
    if (!_reconnectBackoff.wake() && !_reconnecting) unawaited(_reconnect());
    // The wake's background time is short; give the attempt most of it.
    if (await _waitUntil(
      () => engine.isConnected,
      const Duration(seconds: 20),
    )) {
      return RestoreWakeOutcome.connected;
    }
    if (_disposed || paired == null) return RestoreWakeOutcome.notHandled;
    // Note: one re-arm per 10 min. A band that is reachable yet refuses
    // this engine would otherwise wake → fail → re-arm → wake every ~20 s and
    // drain the battery; past the cap the wake falls back to the old
    // headless-drain-then-idle path until the next real disconnect re-arms.
    final last = _lastRestoreRearmAt;
    final now = DateTime.now();
    if (last != null && now.difference(last) < const Duration(minutes: 10)) {
      _log('[RESTORE] wake — no link again within 10 min; not re-arming');
      return RestoreWakeOutcome.notHandled;
    }
    _lastRestoreRearmAt = now;
    _log('[RESTORE] wake — no link inside the window; re-arming recovery');
    await _armRecovery();
    return RestoreWakeOutcome.rearmed;
  }

  DateTime? _lastRestoreRearmAt;

  void _startReconnectSupervisor() {
    _reconnectSupervisor ??= Timer.periodic(
      _reconnectSupervisorInterval,
      (_) => _superviseReconnect(),
    );
  }

  /// Stop supervising. Called from `dispose` and from every path that stops
  /// wanting a link at all (unpair / endSession) — otherwise the tick outlives
  /// its purpose and keeps poking the engine every few minutes forever.
  void _stopReconnectSupervisor() {
    _reconnectSupervisor?.cancel();
    _reconnectSupervisor = null;
    // Cancelling the timer is not enough: a `_reconnect()` can still be parked
    // inside `waitForOsAutoConnect` for up to 15 minutes. Bumping the
    // generation retires it — it exits at its next loop check and its `finally`
    // leaves the flags alone. Without this, `endSession()` followed by a fresh
    // `openSession()` lets that zombie wake up and become the live loop,
    // reconnecting and re-running the whole post-connect block underneath the
    // new session.
    _reconnectGeneration++;
    _reconnectBackoff.wake();
    _reconnecting = false;
    _attemptStartedAt = null;
    engine.clearReconnecting();
  }

  void _superviseReconnect() {
    if (_disposed) return;
    final action = superviseReconnect(
      paired: paired != null,
      keepAlive: _keepAlive,
      connected: engine.isConnected,
      loopRunning: _reconnecting,
      connectInFlight: busy,
      attemptRunningFor: _attemptStartedAt == null
          ? null
          : engine.policyNow().difference(_attemptStartedAt!),
    );
    switch (action) {
      case ReconnectSupervisorAction.none:
        return;
      case ReconnectSupervisorAction.start:
        _log(
          '[RECONNECT] supervisor: disconnected with no loop running — '
          'starting one.',
        );
        unawaited(_reconnect());
      case ReconnectSupervisorAction.restartStale:
        _log(
          '[RECONNECT] supervisor: the current attempt has been running '
          'since $_attemptStartedAt with no link — treating it as wedged '
          'and starting a fresh loop.',
        );
        _reconnecting = false;
        _attemptStartedAt = null;
        unawaited(_reconnect());
    }
  }

  void _startBackfillTimer() {
    if (!_keepAlive || paired == null || !engine.isConnected) return;
    _backfillTimer ??= Timer.periodic(AppState._backfillInterval, (_) {
      unawaited(_runPeriodicBackfill());
    });
  }

  void _stopBackfillTimer() {
    _backfillTimer?.cancel();
    _backfillTimer = null;
  }

  Future<void> _runPeriodicBackfill() async {
    if (!_keepAlive || paired == null || busy || _reconnecting) return;
    if (!engine.isConnected) return;
    final generation = _reconnectGeneration;
    bool current() =>
        !_disposed &&
        !_resetting &&
        _keepAlive &&
        generation == _reconnectGeneration;
    // BACKGROUND: leave periodic offloads to the engine's own timer, which is
    // floored by `BackfillPolicy` (900 s + an empty-streak backoff). This timer
    // runs every 10 minutes and drives `requestHistorySync()`, whose `manual`
    // trigger is deliberately NEVER floored — so backgrounded, the two together
    // meant a radio-waking offload round roughly every ten minutes all day and
    // all night, bypassing the very rate limit written to prevent that (issue
    // #200). Foreground keeps the faster cadence: the user can see the data.
    if (_background) {
      // The OFFLOAD is what we're skipping — the engine's own floored timer
      // owns that. The wake-window re-plan is NOT the engine's: nothing else
      // re-evaluates it on a stable connection, and it only flips on as the
      // 90-minute pre-wake window opens. Skipping it outright meant a band
      // that connected at 22:00 and stayed connected never armed high-frequency
      // sync for that night at all.
      //
      // Throttled to every 25 min while backgrounded (every third 10-min
      // tick): the plan's input (habitual wake median off 14 derived days)
      // changes at most once a day, and the window it arms is 90 min wide —
      // a ~30-min check still opens it with ≥60 min of lead. Re-running the
      // 14-day DB read + JSON decode every 10 min all night bought nothing.
      final lastRefresh = _lastWakeWindowRefreshAt;
      if (lastRefresh == null ||
          DateTime.now().difference(lastRefresh) >=
              const Duration(minutes: 25)) {
        _lastWakeWindowRefreshAt = DateTime.now();
        // Absorbs its own failure.
        await _refreshHighFreqWakeWindow();
        if (!current()) return;
      }
      _log(
        'Periodic history refresh skipped — backgrounded; the engine\'s '
        'floored 15-min backfill owns the offload.',
      );
      return;
    }
    if (_syncBurst != null) {
      _log(
        'Periodic history refresh skipped — a sync burst is already running.',
      );
      return;
    }
    try {
      await _refreshHighFreqWakeWindow();
      if (!current()) return;
      _log('Periodic history refresh — requesting another offload.');
      final report = await _kickSyncBurst(kickFirst: true);
      if (!current()) return;
      _log(
        'Periodic backlog check: ${report.records} records '
        '(${report.complete ? "complete" : "stopped early"}).',
      );
      if (report.records > 0) {
        _deriveScheduler.markStoredData();
      }
    } catch (e) {
      _log('Periodic history refresh failed: $e');
    }
  }

  /// The in-flight historical burst, or null. SINGLE-FLIGHT: openSession and
  /// _reconnect fire the burst unawaited (live streams come up immediately);
  /// this guard makes sure a periodic/forced/manual resync can never start a
  /// SECOND overlapping burst against the same drain controller.
  Future<SyncReport>? _syncBurst;

  /// Start (or join) the historical sync burst. If a burst is already running,
  /// the existing one's future is returned — callers never overlap.
  Future<SyncReport> _kickSyncBurst({required bool kickFirst}) {
    final existing = _syncBurst;
    if (existing != null) return existing;
    final fut = _runSyncBurst(kickFirst: kickFirst).whenComplete(() {
      _syncBurst = null;
    });
    _syncBurst = fut;
    return fut;
  }

  Future<SyncReport> _runSyncBurst({
    required bool kickFirst,
    // A band that hasn't synced for days can hold a HUGE flash backlog (observed:
    // ~2 weeks / hundreds of thousands of records), and an RTC-loss can leave a
    // large frozen-timestamp block the drain must grind THROUGH to reach newer
    // data. 6 sessions wasn't enough to catch up; 20 lets a big backlog drain in
    // one foreground burst. Each session still early-exits on completion / no
    // real progress, so this only runs long when there's genuinely a lot to pull.
    int maxSessions = 20,
  }) async {
    final generation = _reconnectGeneration;
    final remoteId = paired?.remoteId;
    bool current() =>
        !_disposed &&
        !_resetting &&
        generation == _reconnectGeneration &&
        paired?.remoteId == remoteId;
    var last = SyncReport(0, 0, false);
    // Only a fresh connection's INIT asks the band for history. A reused link
    // ("already connected — reusing") or one whose earlier offload ended had
    // nothing in flight, so waiting without asking sat out the 60 s idle
    // timeout and drained 0 records. Ask when no offload
    // is active, and once more if a wait we did not kick ends empty.
    var retriedEmpty = false;
    for (var i = 0; i < maxSessions && engine.isConnected && current(); i++) {
      // Terminal `Stuck`: a burst failed validation
      // 15 times and the abort went out, so this connection's history is over.
      // The engine refuses every further drain trigger, but stopping here too
      // keeps the loop from spending its remaining sessions waiting out an idle
      // timeout apiece against a link that will never answer.
      if (engine.historyStuckThisSession) {
        _log(
          'Backfill stop — history is terminal (Stuck) for this connection; '
          'the band keeps its checkpoint until the next one.',
        );
        break;
      }
      // rec_ts_hw, not DecodedStore.lastRecTs() — see the boot-time seed above
      // for why: an R10-lite-heavy backlog can genuinely advance without ever
      // touching decoded_onehz, and this "did we make progress" check must not
      // mistake that for a stuck drain (spin-guard/backlogRemains below read
      // frontierAfter too).
      final frontierBefore = await CursorStore.readInt('rec_ts_hw');
      if (!current()) break;
      final recordsBefore = engine.historyRecordCount;
      final kicked = kickFirst || i > 0 || !engine.offloadActive;
      if (kicked) {
        await engine.requestHistorySync();
      }
      if (!current()) break;
      kickFirst = false;
      final report = await engine.runSync(
        timeout: const Duration(seconds: 180),
      );
      last = report;
      if (!current()) break;
      final frontierAfter = await CursorStore.readInt('rec_ts_hw');
      if (!current()) break;
      // Refresh the freshness signal the "last data" banner reads from EVERY
      // burst session, not just at app boot. `_lastRecTs` was previously only
      // ever seeded in `_init()` — during a real historical drain, records go
      // through `_DrainController.onHistoricalRecord` → `onCommitBatch`
      // (bypassing `_onRecord`'s in-memory bump, which only fires on the rare
      // pre-drain-setup fallback path), so a session left open kept showing
      // "more than an hour behind" no matter how much fresh data actually
      // synced, until the app was fully restarted. Bump + notify here so the
      // UI reflects real progress as it happens, mid-burst.
      if (frontierAfter != null && frontierAfter > (_lastRecTs ?? 0)) {
        _lastRecTs = frontierAfter;
        notifyListeners();
      }
      final strapNewest = engine.strapHistoryNewestTs;
      final frontierAdvanced =
          frontierAfter != null &&
          (frontierBefore == null || frontierAfter > frontierBefore);
      final backlogRemains =
          strapNewest != null &&
          frontierAfter != null &&
          (strapNewest - frontierAfter) > 300;
      await SyncLedgerStore.upsertEntry(
        status: report.complete ? 'complete' : 'session_end',
        metaPatch: {
          'frontier_before_ts': frontierBefore,
          'frontier_after_ts': frontierAfter,
          'frontier_advanced': frontierAdvanced,
          'strap_history_newest_ts': strapNewest,
          'backlog_remains': backlogRemains,
          'session_index': i + 1,
          'max_sessions': maxSessions,
        },
      );
      if (report.batches == 0) {
        if (!kicked && !retriedEmpty) {
          retriedEmpty = true;
          _log(
            'Backfill retry — the wait we did not kick drained nothing; '
            'asking the band.',
          );
          continue; // i > 0 now, so the next session requests history.
        }
        _log('Backfill stop — no batch ACKs; trim did not advance.');
        break;
      }
      if (report.complete && !backlogRemains) {
        _log('Backfill stop — history complete acknowledged by strap.');
        break;
      }
      if (!frontierAdvanced && !backlogRemains) {
        // Frontier didn't advance AND the strap reports nothing newer than what
        // we already hold → genuinely nothing more to pull (or a pure re-send).
        _log(
          'Backfill stop — frontier did not advance and no backlog remains '
          '(strap newest=$strapNewest, frontier=$frontierAfter).',
        );
        break;
      }
      if (!frontierAdvanced && engine.historyRecordCount <= recordsBefore) {
        _log(
          'Backfill stop — no new history records; earlier connection totals '
          'are not progress in this attempt.',
        );
        break;
      }
      if (!frontierAdvanced) {
        // Frontier stuck but the strap says it HAS newer data. This happens when
        // a stretch of flash carries STALE/duplicate timestamps — e.g. the band
        // rebooted, lost its RTC, and recorded for a while with a frozen clock
        // before SET_CLOCK re-latched. The rec_ts frontier can't advance across
        // that block, but the flash read cursor IS walking forward (batches>0),
        // so DON'T stop — drain through the stale block to reach the newer,
        // correctly-stamped records behind it. Bounded by maxSessions.
        _log(
          'Backfill continuation ${i + 1}/$maxSessions — frontier stuck on a '
          'stale-timestamp block but strap reports backlog '
          '(newest=$strapNewest > frontier=$frontierAfter); draining through.',
        );
        continue;
      }
      if (!backlogRemains) break;
      _log(
        'Backfill continuation ${i + 1}/$maxSessions — '
        'frontier still behind strap newest ($strapNewest > $frontierAfter).',
      );
    }
    return last;
  }

  Future<void> _reconnect() async {
    if (_disposed ||
        _resetting ||
        !_keepAlive ||
        _reconnecting ||
        paired == null) {
      return;
    }
    _reconnecting = true;
    _attemptStartedAt = engine.policyNow();
    final generation = ++_reconnectGeneration;
    final band = paired!;
    bool current() =>
        !_disposed &&
        !_resetting &&
        _keepAlive &&
        generation == _reconnectGeneration &&
        paired?.remoteId == band.remoteId;
    BandOwnership.markForegroundIntent(true);
    _log('[OWNERSHIP] reconnect intent on (${BandOwnership.debugState})');
    try {
      // Keep trying for as long as we still want the link (a session is active) —
      // a runner who left their phone behind can be out of range for an hour.
      // Bounded exponential backoff + jitter, owned by the transport's
      // ReconnectPolicy. The engine's single in-flight guard guarantees this loop
      // can never overlap a foreground connect on the same band.
      int attempt = 0;
      while (current() && !engine.isConnected) {
        attempt++;
        _attemptStartedAt = engine.policyNow();
        // Surface `reconnecting` while the loop backs off, so the UI shows a
        // connecting-style state instead of flat 'disconnected'.
        engine.markReconnecting();
        var connected = false;
        // PER-ATTEMPT containment (issue #208). Everything below can throw —
        // `_ensureForegroundLease`, `_claimBand`/teardown inside connect, the
        // post-connect stream setup. This whole loop used to sit inside ONE
        // try/catch, so a single throw abandoned it permanently: the engine
        // settles on 'disconnected', and the `connected → disconnected` edge
        // that is the loop's only trigger can never fire again — the band never
        // reconnected until the user forgot and re-paired it. A failed attempt is now just a failed attempt.
        try {
          // Wakeable: an iOS restore wake (the band is reachable NOW) ends the
          // backoff early — see [WakeableDelay] and [_onRestoreWake].
          await _reconnectBackoff.wait(engine.reconnectDelay(attempt));
          if (!current()) break;
          await _ensureForegroundLease();
          if (!current()) break;
          connected = await engine.connectToRemoteId(
            band.remoteId,
            generationHint: band.generation,
          );
          if (!current()) break;
          if (connected) {
            // Reclaim the band from the iOS restore central so it stops competing.
            if (_runtimeIsIOS) {
              IosBleRestore.foregroundActive = true;
              await IosBleRestore.setOwnsBand(true, isIOS: _runtimeIsIOS);
              if (!current()) break;
            }
            // Arm the strap's high-frequency sync window when a wake alarm is
            // near (denser flushes ahead of the alarm).
            await _refreshHighFreqWakeWindow();
            if (!current()) break;
            // Live streams come up promptly; the FULL drain (no short timeout —
            // the ENTIRE offline backlog the band flashed while out of range)
            // runs concurrently, single-flight, exactly as in openSession.
            await engine.enableLiveStreams();
            if (!current()) break;
            await engine.getBattery();
            if (!current()) break;
            await engine.getStrapName();
            if (!current()) break;
            // Alarm display comes from the locally-set/persisted value; the
            // GET_ALARM readback is parked (unconfirmed format) — see ble_engine.
            _log('Reconnected — live on; draining backlog in background.');
            unawaited(
              _kickSyncBurst(kickFirst: false)
                  .then((report) async {
                    if (!current()) return;
                    _log(
                      'Reconnect backlog drained: ${report.records} records.',
                    );
                    // Re-evaluate the high-frequency wake window now the backlog
                    // landed.
                    await _refreshHighFreqWakeWindow();
                    if (!current()) return;
                    // Backlog (often an overnight gap) just landed → derive it.
                    // Backgrounded, a flappy link (routine arm-swing dropouts)
                    // reconnects many times an hour; each heavy pass spawns an
                    // isolate and re-stages the pending days, so throttle heavy to
                    // one per 30 min while backgrounded — the interim reconnects
                    // still get a light pass, and the foreground return finalizes
                    // with a real heavy anyway.
                    final now = DateTime.now();
                    final lastHeavy = _lastBackgroundHeavyAt;
                    if (_background &&
                        lastHeavy != null &&
                        now.difference(lastHeavy) <
                            const Duration(minutes: 30)) {
                      _deriveScheduler.markStoredData();
                    } else {
                      if (_background) _lastBackgroundHeavyAt = now;
                      _deriveScheduler.requestHeavy();
                    }
                    notifyListeners();
                  })
                  .catchError((Object e) {
                    _log('Reconnect sync burst failed: $e');
                  }),
            );
            _startBackfillTimer();
            break;
          }
        } catch (e) {
          _log('Reconnect attempt $attempt failed: $e — retrying.');
        }
      }
    } finally {
      if (generation != _reconnectGeneration) {
        // Superseded: the supervisor declared this loop wedged and started a
        // replacement, which now owns the flags and the band claim. Clearing
        // them here would clobber the live loop's state and let the supervisor
        // start a third one.
        _log(
          '[RECONNECT] loop #$generation was superseded — leaving the '
          'replacement\'s state alone.',
        );
      } else {
        // Dropping the link (`endSession`/`unpair`) retires this generation, so
        // a current loop still wants the band: its intent stays on.
        _reconnecting = false;
        _attemptStartedAt = null;
        // A loop that stopped without connecting (disposal, reset, a changed
        // pairing) stops advertising `reconnecting` for a truthful
        // 'disconnected'. No-op after a successful connect (phase `listening`).
        engine.clearReconnecting();
      }
    }
  }
}
