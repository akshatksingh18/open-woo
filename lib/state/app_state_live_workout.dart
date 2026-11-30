part of 'app_state.dart';

/// The live session coach: starting, ticking, pausing and finishing a live
/// workout with its GPS route, voice cues and recovery after a restart, split
/// out of [AppState] by concern.
mixin _LiveWorkoutOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  abstract bool _disposed;
  DeriveScheduler get _deriveScheduler;
  void _log(String line);
  abstract bool _resetting;
  void bumpInsights();
  BleEngine get engine;
  Future<void> forceResync();
  bool get isConnected;
  int? get liveHr;
  abstract bool phoneStepsEnabled;
  void publishSessionChange();
  abstract LocalRepository? repo;
  Future<int> syncPhoneSteps({int days = PhonePedometer.routineSyncDays});
  abstract Map<String, dynamic>? user;

  // ── live session coach ───────────────────────────────────────────────────────
  final _phoneCadence = PhoneCadence();
  ({double spm, String source})? get workoutCadence {
    if (activeWorkout == null || WorkoutClock.current?.pausedAt != null) {
      return null;
    }
    final now = DateTime.now();
    final phone = phoneStepsEnabled ? _phoneCadence.reading : null;
    if (phone != null && phone.fresh(now)) {
      return (spm: phone.spm, source: 'Your phone');
    }
    return null;
  }

  void _startCadence() {
    _phoneCadence.stop();
    final w = activeWorkout;
    if (phoneStepsEnabled &&
        w != null &&
        WorkoutClock.current?.pausedAt == null &&
        (isRunType(w.type) || isWalkType(w.type))) {
      unawaited(
        _phoneCadence.start(() {
          if (!_disposed) notifyListeners();
        }),
      );
    }
  }

  LiveWorkoutState? activeWorkout;
  bool get workoutAwaitingSave =>
      activeWorkout != null && WorkoutClock.current?.end != null;
  Timer? _workoutTimer;
  KmVoice? _workoutVoice;
  WorkoutMeasurements? _workoutMeasurements;
  Future<void>? _movementRead;
  Future<void>? _workoutStartWrite;
  Future<void>? _workoutStopWrite;
  DateTime _movementAt = DateTime.fromMillisecondsSinceEpoch(0);
  int? get workoutStepCount => _workoutMeasurements?.steps;
  int? get workoutHrActiveKcal {
    final w = activeWorkout;
    if (w == null) return null;
    return keytelActiveKcal(
      w.perMinuteHrDense(),
      w.elapsed.inSeconds / 60,
      w.profile,
    )?.kcal.round();
  }

  int? get workoutActiveKcal {
    final w = activeWorkout;
    if (w == null) return null;
    if (!isRunType(w.type) && !isWalkType(w.type)) {
      // The one number every screen shows for this session: MET-only for
      // lifting, the lower of heart rate and MET otherwise (sessionActiveKcal).
      final mins =
          (WorkoutClock.current?.activeSeconds() ?? w.elapsed.inSeconds) / 60;
      return sessionActiveKcal(
        p: w.profile,
        type: w.type,
        minutes: mins,
        meanHr: w.meanHr,
        catalogueMet: w.met,
      )?.round();
    }
    final points = _routeTracker?.acceptedPoints;
    final mix = points != null && points.length > 1
        ? runMix(points)
        : _workoutMeasurements?.mix;
    return workoutMethod1(
      w.type,
      w.profile,
      steps: workoutStepCount,
      mix: mix,
    )?.round();
  }

  int? get workoutAcsmKcal => _workoutMovementKcal(qualified: true);
  int? get workoutMovementEstimateKcal =>
      _workoutMovementKcal(qualified: false);
  int? _workoutMovementKcal({required bool qualified}) {
    final w = activeWorkout;
    if (w == null || (!isRunType(w.type) && !isWalkType(w.type))) return null;
    final points = _routeTracker?.acceptedPoints;
    if (points != null && points.length > 1) {
      final mix = runMix(points);
      final walking = isWalkType(w.type);
      final runM = walking ? 0.0 : mix.runM;
      final walkM = walking ? totalDistanceMeters(points) : mix.walkM;
      if (qualified &&
          (!acsmSpeedSupported(
                running: true,
                meters: runM,
                movingSeconds: mix.runSec,
              ) ||
              !acsmSpeedSupported(
                running: false,
                meters: walkM,
                movingSeconds: walking
                    ? movingSeconds(points).toDouble()
                    : mix.walkSec,
              ))) {
        return null;
      }
      return movementEquationEstimateKcal(
        runMeters: runM,
        walkMeters: walkM,
        runClimbMeters: walking ? 0 : mix.climbM,
        weightKg: w.profile.weightKg,
      )?.round();
    }
    return (qualified
            ? _workoutMeasurements?.acsm(w.type)
            : _workoutMeasurements?.movementEstimate(w.type))
        ?.round();
  }

  Future<void> _refreshWorkoutMovement({
    bool phoneAlreadySynced = false,
    bool fresh = false,
  }) {
    if (_movementRead != null) {
      if (!fresh) return _movementRead!;
      return _movementRead!.then(
        (_) => _refreshWorkoutMovement(phoneAlreadySynced: phoneAlreadySynced),
      );
    }
    final w = activeWorkout, repo = this.repo;
    if (w == null || repo == null) return Future.value();
    final id = w.workoutId;
    final job = (() async {
      await _routeTracker?.flush();
      if (phoneStepsEnabled && !phoneAlreadySynced) {
        await syncPhoneSteps(days: 1);
      }
      final until =
          WorkoutClock.current?.end ??
          WorkoutClock.current?.pausedAt ??
          DateTime.now();
      final m = await WorkoutMeasurements.read(
        repo,
        id,
        w.startTime,
        until,
        w.profile,
      );
      if (!_disposed && identical(activeWorkout, w)) {
        _workoutMeasurements = m;
        _movementAt = DateTime.now();
        final clock = WorkoutClock.current;
        if (clock != null &&
            clock.pausedAt == null &&
            _routeTracker == null &&
            (isRunType(w.type) || isWalkType(w.type))) {
          _workoutVoice?.update(
            m.meters == null ? null : m.meters! / 1000,
            clock.activeSeconds(until),
          );
          clock.spokenKm = _workoutVoice?.spokenKm ?? clock.spokenKm;
          clock.results['voice'] = _workoutVoice?.snapshot();
          clock.save();
        }
        bumpInsights();
        notifyListeners();
      }
    })();
    _movementRead = job;
    return job.whenComplete(() {
      if (identical(_movementRead, job)) _movementRead = null;
    });
  }

  void _onWorkoutPause(bool on) {
    _startCadence();
    unawaited(
      _refreshWorkoutMovement().catchError((Object e) {
        _log('[workout] movement refresh failed: $e');
      }),
    );
    _routeTracker?.setPaused(on);
    activeWorkout?._lastSampleHr = null;
    activeWorkout?._lastSampleSec = null;
    notifyListeners();
  }

  // GPS route tracking for the active run/ride/walk (on-device only). Null when
  // no session is live or the type isn't route-eligible / permission denied.
  RouteTracker? _routeTracker;
  RouteTracker? get routeTracker => _routeTracker;
  double? get trackerDistanceKm =>
      _routeTracker == null ? null : _routeTracker!.distanceMeters.value / 1000;

  // A hike is a walk that goes somewhere, so it records a route like one.
  // Ski and snowboard are deliberately NOT here despite being outdoors: the
  // route screen's hero numbers are distance and pace, and pace down a
  // lift-served descent is not the same claim as pace on a walk — it would
  // read as a performance figure while measuring gravity.

  // `_maxHr` (220 − age, silently substituting age 30 → a flat 190 for every
  // user who skipped the field) and the public `maxHr` that wrapped it are
  // GONE (TS-03a). The live session now carries its own ceiling, resolved once
  // at start from the athlete's age AND the strap that is measuring it
  // ([LiveWorkoutState.hrMax]) — the same `estimatedMaxHr` the day pipeline and
  // the session re-score band on, so the live gauge, the persisted `zone_min`
  // and the detail screen's recomputed `zone_bands` can no longer disagree.
  // `maxHr` had no readers left at all; its doc still claimed the route map
  // used it, and the route map takes its ceiling from the session.

  /// Latest MEASURED nightly resting HR (`metric_series` key 'rhr'), or null
  /// before the first night has been derived. Refreshed on init and whenever a
  /// workout starts, since RHR moves on the scale of weeks.
  double? _nightlyRhr;

  /// The resting-HR anchor for SCORING a live session: the measured nightly
  /// value, else a user-supplied one, else nothing.
  ///
  /// Deliberately no fallback to 60 bpm. That default is
  /// fine for display copy, but as a term inside the Banister formula it would
  /// turn an absent input into a confident-looking strain number — exactly the
  /// fabrication the honesty contract forbids. No anchor, no score.
  double? get _liveRestingHr =>
      _nightlyRhr ?? (user?['resting_hr'] as num?)?.toDouble();

  /// TS-03 — the highest heart rate the band has ever OBSERVED, and the last
  /// 28 nightly resting values. The two anchors [trainingZones] bands on; both
  /// are cross-day reads, so they are cached here rather than queried when a
  /// user taps start. Absent is the ordinary case and yields the age estimate.
  double? _observedCeilingBpm;
  List<double> _rhr28 = const [];

  Future<void> _refreshNightlyRhr() async {
    try {
      _observedCeilingBpm = (await SessionStore.observedHrCeiling())?.bpm;
      _rhr28 = await MetricSeriesStore.trailingValues('rhr', 28);
      final vals = await MetricSeriesStore.trailingValues('rhr', 7);
      if (vals.isEmpty) return;
      _nightlyRhr = vals.last;
      // Adopt it into a session that started before this read completed, but
      // only to FILL A GAP — overwriting an anchor a running session was
      // already scored against would move its number mid-workout.
      final w = activeWorkout;
      if (w != null && w.restingHr == null) {
        w.restingHr = _liveRestingHr;
        notifyListeners();
      }
    } catch (_) {
      /* best effort — falls back to the user-supplied RHR, or abstains */
    }
  }

  /// HR → zone 0..5, through THE app's zone set ([trainingZones]).
  ///
  /// The set is the LIVE SESSION's, not the profile's: it is fixed at start
  /// from the age, the strap actually measuring, the observed ceiling and the
  /// measured resting HR. 0 is the honest answer when there is no set at all
  /// (no age, or an uncalibrated/unstamped band) — which lands every second in
  /// Z0 and persists an empty `zone_min`, rather than banding the whole workout
  /// against a stranger's 190 bpm.
  int _zoneFor(int hr) {
    final set = activeWorkout?.zoneSet;
    if (hr <= 0 || set == null) return 0;
    return set.zoneNumber(hr.toDouble());
  }

  /// The zone the live session is in right now, 1..5, or null at rest / with
  /// no session. Exposed so the live screens read the ONE zone table instead
  /// of keeping a second copy of the thresholds — which is how two screens
  /// end up disagreeing about the same heartbeat.
  int? get liveZone {
    final z = _zoneFor(activeWorkout?.currentHr ?? 0);
    return z == 0 ? null : z;
  }

  /// Distance the live route recorder has measured, km. Null when no route is
  /// being recorded — which is not the same as zero.
  double? get liveDistanceKm {
    final rt = _routeTracker;
    return rt == null
        ? (_workoutMeasurements?.meters == null
              ? null
              : _workoutMeasurements!.meters! / 1000)
        : rt.distanceMeters.value / 1000;
  }

  /// Whether a route recorder is actually running AND fixes are arriving — as
  /// opposed to the activity merely being one that deserves a route, or a
  /// recorder that has gone quiet (no fix for its stall window).
  bool get routeTracking => _routeTracker?.receivingFixes ?? false;

  /// A recorder is armed but no fix is being accepted right now — waiting for
  /// the first one, or the signal went quiet. Distinct from a permission
  /// problem ([routeLocationIssue]), which means nothing is armed at all.
  bool get routeWaitingForFix {
    final rt = _routeTracker;
    return rt != null && rt.isRunning && !rt.receivingFixes;
  }

  bool _workoutStarting = false;

  Future<bool> startWorkout({
    double targetKcal = 300,
    String? workoutId,
    String type = 'other',
    Profile? calculationProfile,
    double? met,
    bool private = false,
  }) async {
    if (_resetting || activeWorkout != null || _workoutStarting) return false;
    _workoutStarting = true;
    final start = DateTime.now();
    final id = workoutId ?? 'w${start.millisecondsSinceEpoch}';
    try {
      _workoutStartWrite = SessionStore.put({
        'id': id,
        'start_ts': start.millisecondsSinceEpoch ~/ 1000,
        'end_ts': null,
        'type': type,
        'status': 'live',
        'source': 'manual',
        'private': private ? 1 : 0,
        'device_family': engine.linkDeviceFamily,
        'created_at': start.millisecondsSinceEpoch,
      });
      await _workoutStartWrite;
      if (_resetting) return false;
      // A deliberate workout start arms the live heart-rate stream if it is not
      // already up.
      if (isConnected && !engine.liveEnabled) {
        unawaited(engine.enableLiveStreams());
      }
      WorkoutClock.begin(
        id,
        start,
        calculationProfile ?? Profile.fromMap(user),
      ).onPauseChanged = _onWorkoutPause;
      _workoutVoice = KmVoice(miles: voiceInMiles);
      _workoutMeasurements = null;
      _movementAt = DateTime.fromMillisecondsSinceEpoch(0);
      _startCadence();
      // A first night may have been derived since init. This read finishes
      // after the session below is constructed, so it back-fills the anchor on
      // `activeWorkout` when it lands rather than blocking the start.
      unawaited(_refreshNightlyRhr());
      // Hold heavy derivation for the session — an isolate spawn mid-ride
      // competes with GPS, the live map and the BLE drain (see
      // DeriveScheduler.setWorkoutActive).
      _deriveScheduler.setWorkoutActive(true);
      // Hold the display for EVERY live session, not just route-eligible ones.
      // Arming this from _maybeStartRouteTracking meant an indoor workout, a
      // location-denied run, and a resumed non-route session all watched the
      // screen sleep mid-set. Released unconditionally on both teardown paths.
      ScreenWake.enable();
      activeWorkout = LiveWorkoutState(
        startTime: start,
        targetKcal: targetKcal,
        workoutId: id,
        type: type,
        age: (user?['age'] as num?)?.round(),
        // Score against the profile the session is performed under.
        profile: calculationProfile ?? Profile.fromMap(user),
        // ...and against the strap performing it. Pinned at start for the same
        // reason the profile is: the link can drop mid-session, and a workout
        // that silently changed zone ceilings halfway through is worse than one
        // scored end-to-end on the band it began on. Null when nothing is
        // linked — unknown provenance, which refuses rather than assuming gen4.
        hrMax: estimatedMaxHr((user?['age'] as num?), engine.linkDeviceFamily),
        // TS-04 — zones are banded on the MEASURED pair when both exist. The
        // anchors are read on the same refresh that loads the nightly resting HR
        // (see [_refreshNightlyRhr]); an anchor that has not landed yet simply
        // yields the age-estimate set, which is what this session would have got
        // before TS-03 anyway.
        zoneSet: trainingZones(
          age: (user?['age'] as num?),
          deviceFamily: engine.linkDeviceFamily,
          observedCeilingBpm: _observedCeilingBpm,
          restingHrHistory: _rhr28,
        ),
        restingHr: _liveRestingHr,
        met: met,
      );
      // Persist the live session (INSERT OR REPLACE — idempotent if repo already
      // inserted this id). Final stats are written on stop.
      publishSessionChange();
      // Never leak a previous periodic tick by overwriting the reference.
      _workoutTimer?.cancel();
      _workoutTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _tickWorkout(),
      );
      notifyListeners();
      _log('Live session started. Goal: ${targetKcal.round()} kcal');
      _startCadence();
      // GPS route: only for run/ride/walk, and only if the user grants location.
      unawaited(_maybeStartRouteTracking(id, type));
      return true;
    } finally {
      _workoutStarting = false;
    }
  }

  /// Why route tracking is NOT running for the current route-eligible workout
  /// (null = no issue / tracking active). Drives the live screen's "Location
  /// off" affordance instead of silently skipping the map.
  GpsPermissionStatus? routeLocationIssue;

  /// Start recording the route if the type is eligible and location permission
  /// is granted. Denial is surfaced (routeLocationIssue) — the workout still
  /// runs without a map, but the user is told why and how to fix it.
  Future<void> _maybeStartRouteTracking(String id, String type) async {
    if (_disposed || _resetting || WorkoutClock.current?.end != null) return;
    // Lowercased for the same reason every other type lookup is: the stored
    // `type` column is free-form text and older rows carry mixed case.
    if (!typeRecordsRoute(type)) return;
    if (_routeTracker != null) return;
    routeLocationIssue = null;
    var perm = GpsPermissionStatus.error;
    try {
      perm = await GpsSource.ensurePermission();
    } catch (_) {
      perm = GpsPermissionStatus.error;
    }
    // The permission round-trip can outlive the whole AppState (a resumed
    // workout kicks this off unawaited during startup), so re-check both.
    if (_disposed || _resetting || workoutAwaitingSave) return;
    // The session may have ended while we awaited the permission dialog.
    if (activeWorkout?.workoutId != id) return;
    if (perm != GpsPermissionStatus.granted) {
      routeLocationIssue = perm;
      _log('Route tracking unavailable: ${perm.name}.');
      notifyListeners();
      return;
    }
    // Continue after any points this session already stored (a resumed
    // workout, or a retry after a permission fix) — see RouteTracker._seq.
    var firstSeq = 0;
    try {
      firstSeq = await WorkoutRouteStore.nextSeq(id);
    } catch (_) {
      // Unknown is not zero: a later seq can only cost a gap in numbering,
      // while 0 would overwrite whatever is stored.
      firstSeq = DateTime.now().millisecondsSinceEpoch;
    }
    if (_disposed ||
        _resetting ||
        workoutAwaitingSave ||
        activeWorkout?.workoutId != id ||
        _routeTracker != null) {
      return;
    }
    WorkoutRoute? savedRoute;
    try {
      savedRoute = await repo?.getWorkoutRoute(id);
    } catch (e) {
      if (_disposed ||
          _resetting ||
          workoutAwaitingSave ||
          activeWorkout?.workoutId != id) {
        return;
      }
      _log('Route tracking preparation failed: $e');
      routeLocationIssue = GpsPermissionStatus.error;
      notifyListeners();
      return;
    }
    if (_disposed ||
        _resetting ||
        workoutAwaitingSave ||
        activeWorkout?.workoutId != id ||
        _routeTracker != null) {
      return;
    }
    final tracker = RouteTracker(
      initialPoints: savedRoute?.points ?? const [],
      sink: (batch) => WorkoutRouteStore.appendPoints(id, [
        for (final p in batch) p.toRow(id),
      ]),
      zoneNow: () => _zoneFor(activeWorkout?.currentHr ?? 0),
      firstSeq: firstSeq,
      onPoint: (point) {
        final clock = WorkoutClock.current;
        if (clock == null ||
            clock.pausedAt != null ||
            !(isRunType(type) || isWalkType(type))) {
          return;
        }
        _workoutVoice?.update(
          trackerDistanceKm,
          clock.activeSeconds(DateTime.fromMillisecondsSinceEpoch(point.tsMs)),
        );
        clock.spokenKm = _workoutVoice?.spokenKm ?? clock.spokenKm;
        clock.results['voice'] = _workoutVoice?.snapshot();
        // Checkpoint once per point; bounded controller state survives a restart.
        clock.save();
      },
    );
    _routeTracker = tracker;
    tracker.setPaused(WorkoutClock.current?.pausedAt != null);
    try {
      tracker.start(GpsSource.stream());
    } catch (_) {
      tracker.dispose();
      _routeTracker = null;
      routeLocationIssue = GpsPermissionStatus.error;
      notifyListeners();
      return;
    }
    notifyListeners();
    _log('Route tracking started for $type.');
  }

  /// Re-attempt route tracking after the user fixed permissions (returns from
  /// Settings). No-op unless a route-eligible session is live without a tracker.
  Future<void> retryRouteTracking() async {
    if (_disposed || _resetting || workoutAwaitingSave) return;
    final w = activeWorkout;
    if (w == null || _routeTracker != null) return;
    await _maybeStartRouteTracking(w.workoutId, w.type);
  }

  /// Reconcile any session row still `status='live'` left over from a
  /// previous run — `stopWorkout()`'s finalize write never happened, almost
  /// certainly because the app was killed/crashed mid-workout. `activeWorkout`
  /// was PURELY in-memory and nothing ever restored it from this row, so after
  /// a restart the mini-player banner / live session screen (and their only
  /// "finish" control) became unreachable — the workout's sole remaining
  /// action was the detail screen's unconditional delete button ("can't stop
  /// workout, only delete"). Called once from [_init].
  ///
  /// - Recent (<= [_kMaxLiveWorkoutAgeMs] old): genuinely resumable —
  ///   rehydrate `activeWorkout` so the normal "hold to finish" flow works
  ///   again. Live per-second tallies (calories, strain, zone minutes) can't
  ///   be reconstructed from a single DB row, so they restart from zero going
  ///   forward rather than being fabricated — honest, not perfect, but no
  ///   worse than the row being permanently un-finishable otherwise.
  /// - Stale (older than the ceiling), or a malformed/second stray row:
  ///   almost certainly not something the user is still "in" — silently
  ///   finalize it (status: 'done') instead of resurfacing a days-old "still
  ///   live" banner. duration_min/calories are left unset rather than guessed
  ///   (we don't know the real end time or effort).
  static const int _kMaxLiveWorkoutAgeMs = 6 * 60 * 60 * 1000; // 6h
  Future<void> _reconcileOrphanedLiveWorkout() async {
    try {
      // Called unawaited from _init(); a concurrent startWorkout() could in
      // principle already be running by the time this DB round-trip resolves.
      // Bail rather than clobber a real,
      // just-started activeWorkout and leak its timer.
      if (_disposed || _resetting || activeWorkout != null) return;
      final rows = await SessionStore.live();
      // RE-CHECK AFTER THE AWAIT. This is kicked unawaited from _init(), one
      // line before `initialized = true` makes the shell interactive — so the
      // user can tap "Start workout" INSIDE this DB round-trip. The pre-await
      // guard alone let us then overwrite a genuinely live `activeWorkout` with
      // the stale row AND assign a second `_workoutTimer` over the live one:
      // the first timer became unreachable, was never cancelled, and kept
      // running _tickWorkout at 2 Hz for the rest of the session — double
      // counting calories/strain/zone-seconds against a workout the user never
      // started.
      if (_disposed || _resetting || activeWorkout != null) return;
      if (rows.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      var resumed = false;
      for (final row in rows) {
        if (_disposed || _resetting) return;
        final startSec = (row['start_ts'] as num?)?.toInt();
        final ageMs = startSec == null ? null : nowMs - startSec * 1000;
        final savedClock = startSec == null
            ? null
            : WorkoutClock.read(
                row['id'] as String,
                DateTime.fromMillisecondsSinceEpoch(startSec * 1000),
              );
        if (!resumed &&
            ageMs != null &&
            ageMs >= 0 &&
            (ageMs <= _kMaxLiveWorkoutAgeMs || savedClock?.end != null)) {
          resumed = true;
          final startMs = startSec! * 1000;
          final id = row['id'] as String? ?? 'w$startMs';
          final clock = savedClock!;
          activeWorkout = LiveWorkoutState(
            startTime: DateTime.fromMillisecondsSinceEpoch(startMs),
            targetKcal: 300,
            workoutId: id,
            type: (row['type'] as String?) ?? 'other',
            age: clock.profile?.ageYears ?? (user?['age'] as num?)?.round(),
            profile: clock.profile ?? Profile.fromMap(user),
            // The same ceiling startWorkout pins. Without it the resumed
            // session's idle gate is null, and WorkoutIdleWatch then counts
            // ANY positive reading as active — a forgotten session idling at
            // resting heart rate would never be asked about after a restart,
            // the exact case the watch exists for.
            hrMax: estimatedMaxHr(
              clock.profile?.ageYears ?? (user?['age'] as num?),
              engine.linkDeviceFamily,
            ),
            restingHr: _liveRestingHr,
          );
          WorkoutClock.current = clock;
          clock.onPauseChanged = _onWorkoutPause;
          if (clock.end != null) {
            activeWorkout!.elapsed = clock.activeDuration();
            notifyListeners();
            return;
          }
          _workoutVoice = KmVoice.restore(
            clock.results['voice'] as Map?,
            spoken: clock.spokenKm,
            miles: voiceInMiles,
          );
          _startCadence();
          // A first night may have been derived since init. This read finishes
          // after the session below is constructed, so it back-fills the anchor on
          // `activeWorkout` when it lands rather than blocking the start.
          unawaited(_refreshNightlyRhr());
          // Never overwrite a live timer reference without cancelling it.
          _workoutTimer?.cancel();
          _workoutTimer = Timer.periodic(
            const Duration(seconds: 1),
            (_) => _tickWorkout(),
          );
          _log(
            '[workout] resumed a live session still running after restart (id=$id).',
          );
          // Re-arm GPS for the REST of the session. Without this a resumed
          // workout recorded no further route at all: the timer/calories/strain
          // all came back, the map silently never did, and the athlete only
          // found out at the finish screen. `_maybeStartRouteTracking` is a
          // no-op for non-route types and re-appends to the SAME workout_route
          // rows (`id` is unchanged), so the pre-restart part of the route is
          // kept and the gap shows honestly as a segment break.
          unawaited(_maybeStartRouteTracking(id, activeWorkout!.type));
          _deriveScheduler.setWorkoutActive(true);
          ScreenWake.enable();
        } else {
          // A stale live row has no end_ts (it was never stopped). We don't
          // know when the workout actually ended, so the honest stamp is
          // reconcile-time (stated as such), not a guess at the real finish
          // (edge#277). `end_ts_fabricated` records that, so every duration,
          // pace and calorie reader skips the row — without the flag it looks
          // like any other finished workout.
          final reconciledEndTs = nowMs ~/ 1000;
          final hadRealEnd = row['end_ts'] != null;
          await SessionStore.put({
            ...row,
            'status': 'done',
            'end_ts': row['end_ts'] ?? reconciledEndTs,
            'end_ts_fabricated': hadRealEnd
                ? (row['end_ts_fabricated'] ?? 0)
                : 1,
          });
          publishSessionChange();
          _log(
            '[workout] finalized a stale live-session row from a previous run (id=${row['id']}).',
          );
        }
      }
      if (!_disposed && !_resetting && resumed) {
        _startCadence();
        notifyListeners();
      }
    } catch (e) {
      _log('[workout] reconcile orphaned live session failed: $e');
    }
  }

  Future<void> stopWorkout() {
    if (_workoutStopWrite != null) return _workoutStopWrite!;
    final job = _stopWorkout();
    _workoutStopWrite = job;
    return job.whenComplete(() {
      if (identical(_workoutStopWrite, job)) _workoutStopWrite = null;
    });
  }

  Future<void> _stopWorkout() async {
    if (activeWorkout == null) return;
    try {
      await _workoutStartWrite;
    } catch (e) {
      _log(
        '[workout] retrying the complete session write after start failure: $e',
      );
    }
    final endedAt = WorkoutClock.current?.end ?? DateTime.now();
    WorkoutClock.current?.finish(endedAt);
    _workoutTimer?.cancel();
    _workoutTimer = null;
    // Recording has ended even if flushing GPS or saving the row fails.
    ScreenWake.release();
    _deriveScheduler.setWorkoutActive(false);
    final clock = WorkoutClock.current;
    var sessionRow = clock?.pendingSession;
    var w = activeWorkout!;
    if (sessionRow == null) {
      // Nullable for the same reason `steps` below is: an unanchored profile
      // means this session was never costed, and a 0 in the column reads as
      // "burned nothing" rather than "not measured".
      try {
        await _movementRead;
        await _refreshWorkoutMovement();
      } catch (e) {
        _workoutMeasurements = null;
        _log('[workout] movement unavailable; preserving the session: $e');
      }
      final activeDuration = Duration(
        seconds:
            WorkoutClock.current?.activeSeconds(endedAt) ?? w.elapsed.inSeconds,
      );
      if (activeDuration < w.elapsed || w.hasSamplesAfter(activeDuration)) {
        w = w.boundedAt(activeDuration, _zoneFor);
        activeWorkout = w;
      }
      w.elapsed = activeDuration;
      final finalKcal = workoutActiveKcal;
      // Nullable: an unmeasured workout must leave the column unset rather than
      // bank a zero that reads as "you took no steps".
      final wSteps = workoutStepCount;
      // Persist the finalized session before clearing the live state. zone_min =
      // the per-zone seconds the 1 Hz tick accumulated (Z1..Z5, minutes).
      final id = w.workoutId;
      final zoneMin = w.zoneMinutes();
      // Older stopped clocks may already contain a trace without a final row.
      // Keep that evidence; a cold accumulator cannot reconstruct sample peaks
      // or duration-weighted means from minute averages.
      final legacyTrace =
          w.perMinuteHrDense().isEmpty &&
          clock?.results['hr'] is List &&
          (clock!.results['hr'] as List).isNotEmpty;
      if (!legacyTrace) {
        clock?.results.addAll({'hr': w.perMinuteHrDense(), 'zones': zoneMin});
      }
      w.elapsed = Duration(
        seconds:
            WorkoutClock.current?.activeSeconds(endedAt) ?? w.elapsed.inSeconds,
      );
      final endTs = endedAt.millisecondsSinceEpoch ~/ 1000;
      // Which strap measured this workout. `putSession` is INSERT OR REPLACE, so
      // an omitted key would blank the stamp startWorkout banked — keep that one
      // when the link has since dropped rather than downgrading a real answer to
      // "unknown".
      final bandFamily =
          engine.linkDeviceFamily ??
          ((await SessionStore.byId(id))?['device_family'] as String?);
      final savedZones = legacyTrace
          ? clock.results['zones'] as List?
          : zoneMin;
      sessionRow = {
        'id': id,
        'start_ts': w.startTime.millisecondsSinceEpoch ~/ 1000,
        'end_ts': endTs,
        'type': w.type,
        'status': 'done',
        'calories': finalKcal,
        // Live saves are active energy by the shown method (workoutActiveKcal).
        'calories_basis': finalKcal == null ? null : kCaloriesBasisActive,
        'strain': w.strain,
        'max_hr': w.maxHrSeen > 0 ? w.maxHrSeen : null,
        'avg_hr': w.meanHr?.round(),
        'duration_min': w.elapsed.inMinutes,
        'zone_min_json': jsonEncode(
          savedZones?.any((v) => v is num && v > 0) == true
              ? savedZones
              : const <num>[],
        ),
        if (wSteps != null && wSteps > 0) 'steps': wSteps,
        'source': 'manual',
        'device_family': bandFamily,
        'created_at': w.startTime.millisecondsSinceEpoch,
      };
      // This write precedes GPS teardown and the final session INSERT. Both can
      // fail; the exact measured evidence must still survive process death.
      clock?.results['pendingSession'] = sessionRow;
    }
    // Also retry a failed staging write before attempting either final write.
    await clock?.persist();
    final id = sessionRow['id'] as String;
    final finalKcal = sessionRow['calories'];
    final rt = _routeTracker;
    if (rt != null) {
      await rt.stop();
      _routeTracker = null;
      routeLocationIssue = null;
    }
    // AWAITED, and the live state is not cleared until it lands. This was
    // fire-and-forget with `activeWorkout = null` on the next line: the
    // in-memory session is the ONLY other copy, so a failed write silently
    // destroyed the whole workout while the summary screen rendered it in full.
    // On a throw the session stays live — every teardown above is idempotent,
    // so calling stopWorkout() again is a clean retry — and the exception
    // propagates instead of being reported as a finished, saved session.
    try {
      await SessionStore.put(sessionRow);
      // The session is durable — tell the screens that read sessions. Without
      // this the Workout tab, which loads once and caches, showed no trace of
      // the workout you had just finished in History, "This week", "Tracked"
      // or the weekly load until the app was restarted.
      publishSessionChange();
    } catch (e) {
      _log('[workout] could not save session $id: $e — keeping it live');
      notifyListeners();
      rethrow;
    }
    // The committed session is authoritative now. Keeping this replay payload
    // would let a later edit be mistaken for an unfinished save.
    clock?.results.remove('pendingSession');
    await clock?.persist().catchError((Object e) {
      _log('[workout] session committed; pending-save cleanup will retry: $e');
    });
    activeWorkout = null;
    WorkoutClock.current = null;
    _workoutVoice = null;
    _startCadence();
    notifyListeners();
    _log(
      finalKcal == null
          ? 'Live session ended. No calorie anchors in the profile.'
          : 'Live session ended. Burned $finalKcal kcal.',
    );
    // A workout often rides the live feed; if the connection blipped during it, the
    // band may hold that window in flash. Pull it now over the live connection so the
    // just-finished session isn't left with a gap.
    unawaited(forceResync());
  }

  /// Tears down the in-memory live-workout state (timer, GPS route tracker,
  /// Live Activity) WITHOUT persisting anything — unlike [stopWorkout], which
  /// finalizes and writes a completed session. Used by [deleteWorkout] below
  /// when the row being deleted happens to be the one currently live: just
  /// nulling `activeWorkout` left the timer still ticking, the route tracker
  /// still appending GPS points, and the Live Activity still showing, all
  /// against a workout id that no longer has a backing DB row.
  Future<void> _cancelActiveWorkoutTeardown() async {
    _workoutTimer?.cancel();
    _workoutTimer = null;
    final rt = _routeTracker;
    _routeTracker = null;
    routeLocationIssue = null;
    // The workout is being deleted or wiped, so its unsaved tail goes with it.
    await rt?.discard();
    ScreenWake.release();
    _deriveScheduler.setWorkoutActive(false);
    activeWorkout = null;
    WorkoutClock.current = null;
    _workoutVoice = null;
    _startCadence();
  }

  /// Delete a stored workout session and, if it happens to be the one
  /// currently tracked as "live", fully tear down that live state too (see
  /// [_cancelActiveWorkoutTeardown]). Previously the UI called
  /// `repo.deleteWorkout(id)` directly — that only removed the DB row, so
  /// deleting a session right after finishing it (before this in-memory
  /// state was independently cleared) could leave the app still showing
  /// "Run live" until a manual refresh/restart; and deleting a workout that
  /// was GENUINELY still live would have left its timer/route tracker/Live
  /// Activity running against a deleted id.
  Future<void> deleteWorkout(String id) async {
    // A live workout is torn down first, so no route save lands after its
    // rows are gone.
    final live = activeWorkout?.workoutId == id;
    if (live) await _cancelActiveWorkoutTeardown();
    await repo?.deleteWorkout(id);
    if (live) notifyListeners();
  }

  /// Ask about a session that has gone quiet — the [WorkoutIdleWatch] ask.
  ///
  /// Once per session EVER, belt and braces: the watch stops on
  /// [WorkoutIdleWatch.confirmFired], and the dedupeKey is claimed
  /// persistently by FiredKeyStore, so even a session resumed after a crash
  /// (same id) cannot re-fire. `confirmFired` only on a real present — a drop
  /// (quiet hours, muted reminders) releases the key and leaves the watch's
  /// retry loop running, which is what turns an overnight ask into the
  /// morning nudge instead of a loss.
  Future<void> _nudgeIdleWorkout(LiveWorkoutState w) async {
    try {
      final id = w.workoutId;
      // A session with a set log has Lift Log's one-hour ask instead (build
      // 86): rest between sets is quiet heart rate, and two asks for one
      // workout is one too many.
      if (await LiftLogDb.forSession(id) case final log? when log.isActive) {
        w.idleWatch.confirmFired();
        return;
      }
      final fired = await NotificationCenter.instance.emit(
        NotificationEvent(
          dedupeKey: '$id:workout_idle',
          category: NotifCategory.reminders,
          // NORMAL: the prompt sanction in classOf requires it, same as the
          // movement and detected-workout prompts.
          priority: NotifPriority.normal,
          title: 'Still working out?',
          body:
              'Nothing above resting effort has been recorded for '
              '${w.idleWatch.nudgeAfter.inMinutes} minutes. If the session '
              'is over, finish it from the Workout tab.',
          date: todayLabel(),
          route: datedRoute(kRouteWorkoutIdle, todayLabel(), id: id),
        ),
      );
      if (fired) {
        w.idleWatch.confirmFired();
        _log('[workout] idle nudge fired for $id');
      }
    } catch (e) {
      _log('[workout] idle nudge skipped: $e');
    }
  }

  void _tickWorkout() {
    // Both workout start paths install the clock with the live state.
    final w = activeWorkout, clock = WorkoutClock.current;
    if (w == null || clock == null) return;

    w.elapsed = Duration(seconds: clock.activeSeconds());
    if (clock.pausedAt != null || clock.end != null) return;
    if (DateTime.now().difference(_movementAt).inSeconds >= 30) {
      unawaited(
        _refreshWorkoutMovement().catchError((Object e) {
          _movementAt = DateTime.now();
          _log('[workout] movement refresh failed: $e');
        }),
      );
    }
    // [liveHr], not `device.liveHr`: a reading that is stale or arriving from a
    // band that has dropped is NOT a measurement of this second, and billing it
    // into the peak, the per-zone seconds and (through accrueHr) strain and
    // calories is how a session that ended at the trailhead came back reading
    // like an hour of zone 3. Absent stays absent — the tick simply skips.
    final hr = liveHr;
    w.currentHr = hr;
    if (hr != null) {
      // Smooth at accrual (issue #127): a raw `> maxHrSeen` would let a 1–2 s
      // PPG spike define the session max. accrueHr feeds the rolling-median peak.
      w.accrueHr(hr);
      // Per-zone time: one tick ≈ one second in the current zone (persisted as
      // zone_min at stop — this is what feeds the Time-in-Zones bar).
      if (hr > 0) w.zoneSeconds[_zoneFor(hr)] += 1;
    }

    // Forgotten-session watch: judged against the SAME gate calories bill
    // with, so "quiet" here means exactly "billed as rest there" (null when
    // the anchors cannot define one — then only absence counts, see
    // WorkoutIdleWatch). The ask is a notification, once per session; the
    // session itself is never touched — there is deliberately no auto-stop.
    final wRhr = w.restingHr;
    final wMax = w.hrMax;
    final idleGate = (wRhr != null && wMax != null)
        ? ana.Calories.activeGateHr(wMax, wRhr)
        : null;
    if (w.idleWatch.onTick(DateTime.now(), hr: hr, gate: idleGate)) {
      unawaited(_nudgeIdleWorkout(w));
    }

    // Neither strain NOR calories is accrued here. `accrueHr` (called above)
    // recomputes both from the session's per-minute HR through the one shared
    // path each has — Banister -> log-squash for strain, and the published
    // Keytel/Harris-Benedict rates behind `Calories.estimateBoutCalories` for
    // kcal. So the live gauge, a manually logged session and the day's own
    // figures all mean the same thing.
    //
    // Calories used to be billed HERE, per second, from an inline copy of
    // Keytel with no activity gate and no resting floor. That copy charged the
    // full active rate at any heart rate the band reported, so the number on
    // the gauge did not survive the re-score of its own stream.
    notifyListeners();
  }
}
