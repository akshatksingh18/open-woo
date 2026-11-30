// AppState — the single ChangeNotifier the UI listens to. Orchestrates the BLE
// engine, local DB writes (raw-first), live telemetry, and the screen data SEAM.
//
// CLOUD EXCISED: there is no backend, no auth, no upload. Records are captured
// locally (raw_records / samples / events in lib/data/db.dart) and that is the
// system of record. Screens read through `repo` (a LocalRepository — the seam to
// the future on-device analytics re-layer); they no longer talk to a server.
//
// Onboarding gate (see app.dart):
//   not paired → Pairing (LOCAL device pref)
//   else       → main Shell (auto-connect saved band, drain, go live)

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:band_analytics/onehz.dart' as ana;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/widgets.dart';

import '../ble/accessory_setup.dart';
import '../ble/ble_engine.dart';
import '../gps/live_cadence.dart';
import '../ble/ble_state.dart'
    show AlarmConfirmation, AlarmEffect, SyncActivityWindow;
import '../ble/ios_ble_restore.dart';
import '../compute/derivation_engine.dart';
import '../compute/derive_scheduler.dart';
import '../compute/manual_session.dart'
    show kCaloriesBasisActive, strainFromPerMinuteHr;
import '../compute/hr_max.dart';
import '../compute/profile.dart';
import '../compute/streak.dart' show StepGoals;
import '../data/profile_history.dart';
import '../data/calculation_store.dart';
import '../data/lift_reminders.dart' show LiftReminders;
import '../data/pushup_reminders.dart' show Pushups;
import '../gps/workout_clock.dart';
import '../gps/workout_measurements.dart';
import '../gps/run_analysis.dart' show runMix;
import '../gps/route_math.dart' show totalDistanceMeters, movingSeconds;
import '../gps/run_voice.dart';
import '../gps/run_history.dart' show runsChanged, isRunType, isWalkType;
import '../data/day_label.dart';
import '../data/auto_backup.dart' show BackupCadence, BackupOutcome, runBackup;
// `runBackupIfDue` is also the name of the AppState method below, so the pure
// scheduler is imported under an alias rather than shadowed by it.
import '../data/auto_backup.dart'
    as backup
    show runBackupIfDue, withoutBackupsDuringReset;
import '../data/backup_passphrase.dart';
import '../platform/signing_profile.dart';
import 'prefs.dart';
import '../data/db.dart';
import '../data/day_zone_store.dart';
import '../data/lift_log.dart' show LiftLogDb;
import '../data/local_repository.dart';
import '../gps/gps_source.dart';
import '../gps/route_tracker.dart';
import '../gps/route_models.dart' show WorkoutRoute;
import '../gps/route_types.dart';
import '../gps/screen_wake.dart';
import '../data/local_repository_impl.dart';
import '../data/series_codec.dart';
import '../notify/battery_forecast.dart';
import '../notify/notification_center.dart';
import '../notify/notification_event.dart';
import '../notify/notification_prefs.dart';
import '../platform/phone_pedometer.dart';
import '../import/noop_import.dart';
import '../import/vendor_import.dart';
import '../data/models.dart';
import '../data/nutrition_store.dart' show NutritionDb, autoCountKcalGoal;
import '../data/food_day_reminder.dart' show FoodDayReminder;
import '../notify/device_alerts.dart';
import '../notify/notification_log.dart';
import '../notify/notification_service.dart';
import '../notify/tap_router.dart';
import '../sync/background_sync.dart' show checkSyncStaleness;
import '../sync/band_ownership.dart';
import '../sync/high_freq_wake_window.dart';
import '../sync/ios_bg_task.dart';
import '../sync/paired_device.dart';
import '../sync/sync_policy.dart'
    show
        isLinkStale,
        ReconnectSupervisorAction,
        RestoreWakeOutcome,
        superviseReconnect,
        WakeableDelay;
import '../sync/file_log.dart';
import 'workout_idle.dart';

part 'app_state_backup.dart';
part 'app_state_sleep_edits.dart';
part 'app_state_pairing.dart';
part 'app_state_alarm.dart';
part 'app_state_session.dart';
part 'app_state_live_workout.dart';
part 'app_state_imports.dart';
part 'app_state_phone_steps.dart';
part 'app_state_reset.dart';
part 'app_state_sync.dart';
part 'live_workout_state.dart';

/// The onboarding/app gate states, in order. See [AppState.route].
/// Flow: loading → pairing → profile (only if incomplete) → shell. The profile
/// step collects age/weight/height/sex so the on-device analytics can
/// personalize (HRmax, calories, TRIMP); it's skipped once those are set.
///
/// [failed] is start-up itself failing — a state the app can BE in, with a name
/// and a retry, rather than the bare untimed spinner [loading] used to sit on
/// forever when anything in `_init` threw.
enum AppRoute { loading, failed, welcome, pairing, profile, shell }

/// The healed pairing to persist when the band reports [reportedSerial], or
/// null when nothing should change.
///
/// HEALS ONLY — it can never CREATE a pairing. The old inline form guarded on
/// `cleanSn != paired?.serial`, which is TRUE when `paired == null`, and then
/// rebuilt a PairedDevice from `paired?.remoteId ?? state.address`. BleEngine's
/// `_teardownSession` never clears `state.serial`/`state.address` (both are set
/// once in `_doConnect`), so a stale engine-state callback arriving AFTER the
/// user unpaired — e.g. the reconnect loop waking from its backoff delay and
/// calling `engine.clearReconnecting()` in its `finally`, which flips the phase
/// to idle and fires `onState` — silently re-created the pairing on disk and
/// bounced the app from Pairing straight back to the Shell. Unpair/sign-out was
/// undone with no user action at all.
PairedDevice? healedPairing(PairedDevice? current, String? reportedSerial) {
  if (current == null) return null; // nothing to heal — do NOT pair
  final clean = cleanDeviceLabel(reportedSerial);
  if (clean == null || clean == current.serial) return null;
  if (current.remoteId.isEmpty) return null;
  return PairedDevice(current.remoteId, clean, generation: current.generation);
}

class AppState extends ChangeNotifier
    with
        _BackupOps,
        _SleepEditOps,
        _PairingOps,
        _AlarmOps,
        _SessionOps,
        _LiveWorkoutOps,
        _ImportOps,
        _PhoneStepsOps,
        _ResetOps,
        _SyncOps {
  /// Set in [dispose]. Async work that resumes AFTER teardown must not touch
  /// state or call notifyListeners() — see dispose()'s own note about
  /// notifying a disposed ChangeNotifier (which throws in release). Timers are
  /// cancelled there, but an already-suspended `await` cannot be, so every
  /// continuation past an await in this class needs to re-check this.
  @override
  bool _disposed = false;

  /// "Delete everything", and mean it.
  ///
  /// The old reset walked `availableDays()` — the non-skipped DERIVED days —
  /// and deleted those, which left about twenty tables standing: blood panels,
  /// every meal, every medication dose, every breathing session, every logged
  /// set, the rolling baselines, the raw of any day that never derived. It
  /// then removed exactly two preferences, so the install id, the consent
  /// flags, the keychain API key, the home-screen widget's copy of yesterday's
  /// readiness and every scheduled notification all survived a dialog that
  /// said they would not.
  ///
  /// Order matters and is deliberate:
  ///   1. Stop the network paths FIRST. Everything below takes time, and a
  ///      derive or backup finishing mid-reset must not upload or write a
  ///      snapshot of data the user just asked to destroy.
  ///   2. The database, then the preferences, then the keychain — the reads
  ///      that could re-create state are all downstream of the writes.
  ///   3. [signOut] last, because it flips the route and the UI unwinds.
  @override
  bool _resetting = false;

  static const Duration pullRefreshCap = Duration(seconds: 60);

  static const Duration foregroundRefreshEvery = Duration(minutes: 5);

  /// How old a live HR reading may be and still be a reading of NOW.
  ///
  /// CALIBRATION KNOB. The foreground stream delivers roughly 1 Hz, so this is
  /// about ten missed frames: long enough to ride out a radio hiccup, short
  /// enough that a band which stopped reporting is not still being billed as a
  /// live measurement. Widen it if real straps turn out to gap more than this
  /// under load.
  static const Duration liveHrMaxAge = Duration(seconds: 10);

  @override
  late final BleEngine engine;
  @override
  PairedDevice? paired;
  @override
  BandLease? _foregroundLease;

  /// SEAM: the screen data layer. Wired to [LocalRepositoryImpl] in the ctor —
  /// it reads the precomputed day_result / metric_series rows (ZERO heavy
  /// compute on read). Screens still guard on `repo == null` exactly as they did
  /// on `api`.
  @override
  LocalRepository? repo;

  /// Whether this process has run `repairSessionCalorieBasis`.
  bool _calorieBasisRepaired = false;

  /// The on-device compute orchestrator. Kicked (light) after every drain/flush
  /// completion, and (heavy) on foreground finalize + throttled reconnect
  /// backlogs. (The old WorkManager background heavy pass was removed — see the
  /// tombstone in lib/compute/background_derivation.dart.)
  // `background` is final on the engine and picks the concurrency + per-day
  // timeout, so seeding the scheduler alone left a headless first sweep running
  // the foreground budget. Late-initialized, so this reads the value both
  // constructors have already set by the time anything touches `_derive`.
  @override
  late final DerivationEngine _derive = DerivationEngine(
    log: _log,
    background: _background,
    onSessionChanged: publishSessionChange,
  );
  @override
  late final DeriveScheduler _deriveScheduler = DeriveScheduler(
    run: ({required DeriveJobKind kind}) =>
        _afterDrain(heavy: kind == DeriveJobKind.heavy),
    holdWhileBackgrounded: _runtimeIsIOS,
    engineBusy: () => _derive.running,
    log: _log,
    onChanged: notifyListeners,
  );

  /// Profile fed to the analytics (HRmax/calories/TRIMP personalization).
  @override
  Profile get _profile => Profile.fromMap(user);

  @override
  DeviceState get device => engine.state;
  final DeviceAlerts _deviceAlerts = DeviceAlerts();

  Sample? lastSynced;
  // REAL device time (epoch SECONDS) of the newest record we hold — the band's
  // own clock, NOT when the BLE frame arrived. During a flash backfill, frames
  // land "just now" but carry hours-old records; THIS is the timestamp the
  // "last data: …" indicator must show. Seeded from the DB at init, advanced as
  // durable historical records flow in; ephemeral live frames never advance it.
  @override
  int? _lastRecTs;
  final List<String> logLines = [];
  @override
  bool busy = false;

  @override
  bool _keepAlive = false;
  @override
  bool _reconnecting = false;

  /// When the current reconnect ATTEMPT started, for the supervisor's
  /// staleness check (issue #208). Per-attempt, not per-loop: a loop against a
  /// band left at home legitimately runs for hours, so loop age says nothing
  /// about whether anything is stuck — only an attempt that never returns does.
  @override
  DateTime? _attemptStartedAt;

  /// Which reconnect loop is the live one. Bumped whenever a loop starts, so a
  /// loop that was declared wedged and replaced can recognise itself as
  /// superseded if it ever unblocks: without this its `finally` would clear the
  /// REPLACEMENT's `_reconnecting`/`_attemptStartedAt`, and the supervisor
  /// would then start a third loop while two are already connecting.
  @override
  int _reconnectGeneration = 0;

  /// Level-triggered reconnect supervision. The loop's only trigger used to be
  /// the `connected → disconnected` edge, so any abandoned loop was permanent.
  /// This ticks regardless of edges and re-arms — see [superviseReconnect].
  @override
  Timer? _reconnectSupervisor;
  @override
  Timer? _backfillTimer;
  String _prevConn = 'disconnected';
  // Last battery snapshot pushed to the Band Battery widget — so we only reload
  // the widget when pct/charging actually change (the engine-state hook fires
  // ~1 Hz on live HR). -2 = never pushed.
  int? _storedBatteryPct;

  /// Raw strapName last seen from the engine — change-gates the per-tick
  /// cleanDeviceLabel/Prefs work in [_onEngineState].
  @override
  String? _lastSeenStrapNameRaw;

  /// Band id last seen from the engine — change-gates the `device.adapter_id`
  /// write in [_onEngineState].
  @override
  String? _lastSeenGeneration;

  /// Minute-of-day last checked by [_maybeWarnOvernightBattery]'s clock
  /// pre-gate (it runs off the ~1 Hz engine-state pipeline).
  int? _lastForecastGateMin;

  /// Last backgrounded heavy-derive request — throttles reconnect-driven heavy
  /// passes while a flappy link churns in the background (30-min floor).
  @override
  DateTime? _lastBackgroundHeavyAt;

  /// When a calculation pass last rewrote today's day row. Pull-to-refresh
  /// waits for this, not for the whole multi-day pass.
  @override
  DateTime? _todayDerivedAt;

  /// Longest pull-to-refresh waits for today's calculation before the spinner
  /// stops; Today still updates by itself when that calculation lands.
  static const Duration pullTodayWait = Duration(seconds: 15);

  /// Last backgrounded wake-window re-plan (its inputs change at most daily;
  /// see the throttle in [_runPeriodicBackfill]).
  @override
  DateTime? _lastWakeWindowRefreshAt;

  /// Last time the overnight battery forecast ran. `_onEngineState` fires on
  /// every device-state update, and the forecast reads a few hundred rows, so
  /// it is throttled rather than run per tick. The user-visible fire-once
  /// guarantee comes from the dedupeKey, not from this.
  DateTime? _lastBatteryForecastAt;
  bool? _storedBatteryCharging;
  bool? _storedBatteryWristOn;
  bool initialized = false;

  /// True while the app is backgrounded. On iOS we KEEP the BLE connection alive in
  /// this state (see [pauseForBackground]) so the OS keeps resuming us per BLE
  /// notification and the live drain continues.
  @override
  bool _background = false;

  bool get isPaired => paired != null;

  // Foreground only (backgrounded, the engine's floored timer owns offloads):
  // every 5 minutes while the app is open, so the screen keeps up with the band.
  static const Duration _backfillInterval = Duration(minutes: 5);

  // ── local profile (was server-side; now device-local) ───────────────────────
  // CLOUD EXCISED: the user's name/sex/age/height/weight + prefs (track_cycle,
  // step_goal, resting_hr…) used to live on the backend behind the JWT. They are
  // now a small LOCAL map persisted in shared_preferences. This is the on-device
  // profile the analytics re-layer will read for personalization. `null` until set.
  static const String _kProfile = 'local_profile_json';
  @override
  Map<String, dynamic>? user;

  // ── onboarding choice (new vs existing v2 user) ─────────────────────────────
  // 'new' | 'existing' | null (not chosen yet → the welcome screen shows). Once
  // set, the welcome screen never reappears (a returning paired user also skips
  // it). Persisted so a relaunch mid-onboarding doesn't re-prompt.
  static const String _kOnboard = 'onboarding_choice';
  @override
  String? _onboardChoice;

  Future<void> _loadProfile() async {
    autoCountKcalGoal = null;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kProfile);
    if (raw != null) {
      try {
        user = (jsonDecode(raw) as Map).cast<String, dynamic>();
        autoCountKcalGoal = (user?['kcal_target'] as num?)?.toDouble();
      } catch (_) {
        /* ignore corrupt blob */
      }
    }
    _onboardChoice = prefs.getString(_kOnboard);
    phoneStepsEnabled = prefs.getBool(_PhoneStepsOps._kPhoneSteps) ?? false;
    // Steps only exist if a real pedometer measured them, so kick the phone
    // pull early. This is BEST-EFFORT and establishes no ordering: it is
    // unawaited, so a derive pass can read `live_coverage` while the sync is
    // still in flight and that day then derives without phone steps. It
    // Calculated activity self-heals on the next light pass; measured counts
    // publish as soon as syncPhoneSteps commits, independent of that pass.
    //
    // ROUTINE window only (2 days, ~48 platform round trips). Each hourly
    // bucket is one platform call, so the 7-day backfill window is up to 168 of
    // them; only today can still change, and only yesterday if the app did not
    // run then. The full window runs on the explicit gestures instead.
    if (phoneStepsEnabled) {
      unawaited(syncPhoneSteps());
      unawaited(_refreshPhoneStepsToday());
    }
  }

  /// New-user path: record the choice and advance (welcome → pairing → profile).
  Future<void> chooseNewUser() async {
    await Prefs.saveValues({_kOnboard: 'new'});
    _onboardChoice = 'new';
    notifyListeners();
  }

  /// Mark onboarding complete after a file import (welcome → import flow). No-op
  /// if a choice was already made (a returning user importing from Profile). The
  /// route then advances past `welcome` to pairing → profile → shell.
  Future<void> completeImportOnboard() async {
    if (_onboardChoice != null) return;
    await Prefs.saveValues({_kOnboard: 'imported'});
    _onboardChoice = 'imported';
    notifyListeners();
  }

  /// Merge + persist local profile fields. Returns the updated map. Replaces the
  /// old cloud PATCH /profile (no network).
  @override
  Future<void> _profileWrite = Future.value();
  Future<Map<String, dynamic>> updateProfile(Map<String, dynamic> fields) {
    if (_resetting) return Future.error(StateError('Reset is in progress'));
    final next = _profileWrite.then((_) => _updateProfile(fields));
    _profileWrite = next.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) {},
    );
    return next;
  }

  Future<Map<String, dynamic>> _updateProfile(
    Map<String, dynamic> fields,
  ) async {
    final next = {...?user, ...fields};
    for (final key in ['weight_kg', 'height_cm', 'age']) {
      final v = next[key];
      if (v != null && (v is! num || !v.isFinite || v <= 0)) {
        throw ArgumentError('Invalid $key');
      }
      if (v is num &&
          ((key == 'age' && (v > 120 || v != v.round())) ||
              (key == 'height_cm' && (v < 30 || v > 280)) ||
              (key == 'weight_kg' && (v < 1 || v > 500)))) {
        throw ArgumentError('Invalid $key');
      }
    }
    await NutritionDb.freezeCounting(await LocalDb.instance, goalKnown: true);
    final prefs = await SharedPreferences.getInstance();
    final previous = {
      ProfileHistory.key: await CalculationStore.read(ProfileHistory.key),
      StepGoals.key: await CalculationStore.read(StepGoals.key),
      _kProfile: prefs.getString(_kProfile),
    };
    try {
      if (fields.containsKey('step_goal')) {
        final raw = next['step_goal'];
        if (raw is! num ||
            !raw.isFinite ||
            raw != raw.round() ||
            raw < 500 ||
            raw > 100000) {
          throw ArgumentError('Invalid step goal');
        }
        await StepGoals.change(
          (user?['step_goal'] as num?)?.toInt() ?? 8000,
          raw.toInt(),
        );
      }
      await ProfileHistory.record(user, next);
      if (!await prefs.setString(_kProfile, jsonEncode(next))) {
        throw StateError('Profile could not save');
      }
    } catch (_) {
      for (final entry in previous.entries) {
        final key = entry.key, old = entry.value;
        if (key == _kProfile) {
          await Prefs.saveValues({key: old});
        } else {
          if (old == null) {
            await CalculationStore.remove(key);
          } else {
            await CalculationStore.write(key, old);
          }
        }
      }
      rethrow;
    }
    user = next;
    autoCountKcalGoal = (next['kcal_target'] as num?)?.toDouble();
    runsChanged();
    bumpInsights();
    notifyListeners();
    return user!;
  }

  /// The single onboarding/route the UI gate is in. `_Gate` selects on THIS so it
  /// rebuilds only on a real route transition — NOT on every ~1 Hz notifyListeners
  /// (live HR, log lines), which used to repaint the whole home stack each second
  /// and starve the background BLE connection.
  AppRoute get route {
    if (initError != null) return AppRoute.failed;
    if (!initialized) return AppRoute.loading;
    // First run, fresh install: offer "existing v2 user vs new user" before we
    // ask anyone to pair. A returning (already-paired) user skips it even if the
    // choice flag predates this build.
    if (_onboardChoice == null && !isPaired) return AppRoute.welcome;
    if (!isPaired) return AppRoute.pairing;
    if (!profileComplete) return AppRoute.profile;
    return AppRoute.shell;
  }

  /// True once the profile has the fields the analytics personalization needs.
  bool get profileComplete => _profile.isComplete;

  /// A tapped notification asks the shell to switch to this tab index. The shell
  /// listens; it resets to -1 after consuming. Kept off the ChangeNotifier path so
  /// a deep-link doesn't repaint the whole tree.
  final ValueNotifier<int> navRequest = ValueNotifier<int>(-1);

  /// A tapped notification may also ask for a SUB-SCREEN on top of the tab
  /// (AI briefing breakdown, journal compose). The shell listens, pushes the
  /// screen and resets to null. Same off-ChangeNotifier design as [navRequest].
  final ValueNotifier<String?> screenRequest = ValueNotifier<String?>(null);

  /// Bumped whenever stored insights change so listeners can re-query without a
  /// full ChangeNotifier repaint.
  final ValueNotifier<int> insightsRevision = ValueNotifier<int>(0);

  /// Only committed battery/charging changes, never the live-HR heartbeat.
  final ValueNotifier<int> batteryRevision = ValueNotifier<int>(0);
  StreamSubscription<String>? _tapSub;

  void _handleTapRoute(String route) {
    // Opened from the phone's own list: read on the Notifications page too.
    unawaited(NotificationLog.instance.markRouteRead(route));
    openRoute(route);
  }

  /// Go where a notification's route points, as a tap on it would.
  void openRoute(String route) {
    final t = resolveTapRoute(route); // pure — lib/notify/tap_router.dart
    screenRequest.value = t.screen;
    navRequest.value = t.tab;
  }

  // Freeze the host read per instance; production callers keep the OS default.
  // The optional value exercises iOS Dart policy with authored native replies.
  @override
  final bool _runtimeIsIOS;

  AppState({bool? isIOS}) : _runtimeIsIOS = isIOS ?? Platform.isIOS {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final isHeadless =
        views.isEmpty ||
        lifecycle == AppLifecycleState.detached ||
        lifecycle == null ||
        lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden;
    _background = isHeadless;

    engine = BleEngine(
      onRecord: _onRecord,
      onState: _onEngineState,
      log: _log,
      onEvent: _onLiveEvent,
      // RESUMABLE SYNC: atomic commit of decoded rows + continuation cursor
      // before the HISTORY_END ACK, and a reader to seed the offload frontier
      // from the durable high-water on (re)connect.
      onCommitBatch: (raws, samples, trimTokenHex, {archives, deviceFamily}) =>
          SyncLedgerStore.commitBatch(
            raws,
            samples,
            trimToken: trimTokenHex,
            archives: archives,
            deviceFamily: deviceFamily,
            onCheckpoint: (msg) => _log('[COMMIT] $msg'),
          ),
      // Pre-setup fallback only: the drain path archives inside commitSyncBatch.
      onArchiveRecord: RawArchiveStore.archive,
      cursorReader: CursorStore.readInt,
      // Debounced compute trigger: with continuous listening there's no discrete
      // "sync done", so the engine coalesces stored-record bursts and fires this
      // once a burst goes quiet. Light pass = freshness-first (TODAY when data has
      // reached today, else the latest pending day). The foreground heavy finalize
      // still runs in openSession after the backlog fully drains.
      onDataStored: _onDataStored,
      onOffloadState: (active) => _deriveScheduler.setOffloadActive(active),
      deriveDataStaleness: () {
        final ts = _lastRecTs;
        if (ts == null || ts <= 0) return const Duration(days: 3650);
        final at = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
        return DateTime.now().difference(at);
      },
      // Foreground-aware debounce tier (see DeriveDebouncer's doc): without
      // this, a catch-up sync's data staleness dropping below the fresh/stale
      // threshold — i.e. records finally reaching "now", exactly what the
      // user is watching for — flips the debounce into its SLOWEST tier
      // (60s quiet / 5min floor) at precisely the worst moment. `_background`
      // already exists for the derive-scheduler's own foreground/background
      // gate (see pauseForBackground/openSession); reusing it here costs
      // nothing new and keeps both signals consistent with each other.
      isForegroundActive: () => !_background,
    );
    // Seed the engine's link-power state (issue #200). `setBackground` is
    // otherwise only called on TRANSITIONS, and a headless start begins
    // backgrounded — without this the very case that most needs the cheap
    // connection interval would run at the fast one until the user next
    // foregrounded the app.
    engine.setBackground(_background);
    // Same reasoning for the derive pacing budget: it defaults to foreground and
    // otherwise only flips on a transition, so a headless start paced its very
    // first sweep as if the app were on screen.
    _deriveScheduler.setBackground(_background);
    repo = LocalRepositoryImpl(
      getProfileMap: () => user,
      onSessionChanged: publishSessionChange,
    );
    // iOS BGProcessing/BGAppRefresh wakes while the FOREGROUND app owns the band
    // skip the headless BLE path (it would fight FBP for the peripheral) — route
    // them to a catch-up pull over the existing live connection instead.
    IosBgTask.foregroundPull = foregroundCatchUp;
    IosBleRestore.onWake = _onRestoreWake;
    _init();
    // Notification taps → request a tab switch (the shell listens to navRequest).
    _tapSub = NotificationService.instance.taps.listen(_handleTapRoute);
    unawaited(NotificationService.instance.consumeLaunchRoute());
  }

  /// Build the object graph WITHOUT running [_init] and without touching a
  /// single platform plugin (no DB read, no prefs load, no BLE session, no
  /// notification/widget channels), so the state machines above can be
  /// unit-tested. Tests only.
  ///
  /// [engine] lets a test substitute a BleEngine subclass (e.g. one whose
  /// stream arming throws). When supplied it is used AS GIVEN — its callbacks
  /// are the test's responsibility, not wired back into this AppState.
  @visibleForTesting
  AppState.forTesting({BleEngine? engine, bool? isIOS})
    : _runtimeIsIOS = isIOS ?? Platform.isIOS {
    _background = false;
    this.engine =
        engine ??
        BleEngine(
          onRecord: _onRecord,
          onState: _onEngineState,
          log: _log,
          onEvent: _onLiveEvent,
        );
  }

  /// Central disposal guard.
  ///
  /// Setting `_disposed` and checking it at each await point only covers the
  /// paths someone remembered to guard. Several notifications reach here from
  /// places that never see that flag — the derive scheduler's `onChanged`
  /// callback, in-flight `_afterDrain()` continuations, BLE engine callbacks —
  /// and notifying a disposed ChangeNotifier throws in release. Overriding the
  /// single funnel every one of them goes through makes the guard total instead
  /// of a list of remembered sites.
  @override
  void notifyListeners() {
    if (_disposed) return;
    // Nobody sees the UI while backgrounded, yet live ingest notified about
    // once a second, running every listening widget's rebuild bookkeeping on
    // short iOS wakes. Coalesce to one notice per
    // [_kBackgroundNotifyEvery]; the first foreground notice flushes at once.
    if (_background && _runtimeIsIOS) {
      _backgroundNotifyTimer ??= Timer(_kBackgroundNotifyEvery, () {
        _backgroundNotifyTimer = null;
        if (!_disposed) super.notifyListeners();
      });
      return;
    }
    _backgroundNotifyTimer?.cancel();
    _backgroundNotifyTimer = null;
    super.notifyListeners();
  }

  static const _kBackgroundNotifyEvery = Duration(seconds: 30);
  Timer? _backgroundNotifyTimer;

  @override
  void dispose() {
    _phoneCadence.stop();
    _syncQuietTimer?.cancel();
    _syncQuietTimer = null;
    _disposed = true;
    final route = _routeTracker;
    _routeTracker = null;
    if (route != null) {
      unawaited(
        route.stop().catchError((Object e) {
          _log('[route] final save during disposal failed: $e');
          route.dispose();
        }),
      );
    }
    unawaited(ScreenWake.release());
    _backgroundNotifyTimer?.cancel();
    // EVERY timer this object owns, not just three of them: _workoutTimer
    // used to survive dispose, and its callback ends in notifyListeners() on
    // a disposed ChangeNotifier (which throws in release).
    _tapSub?.cancel();
    _stopBackfillTimer();
    _stopReconnectSupervisor();
    if (identical(IosBleRestore.onWake, _onRestoreWake)) {
      IosBleRestore.onWake = null;
    }
    _alarmGraceTimer?.cancel();
    _alarmGraceTimer = null;
    _workoutTimer?.cancel();
    _workoutTimer = null;
    BandOwnership.markForegroundIntent(false);
    _releaseForegroundLease();
    _deriveScheduler.dispose();
    stopForegroundRefresh();
    // Owned notifiers/observers.
    navRequest.dispose();
    screenRequest.dispose();
    insightsRevision.dispose();
    batteryRevision.dispose();
    super.dispose();
  }

  /// Arm every periodic/one-shot timer this object owns, so a test can prove
  /// [dispose] actually cancels all of them (an outstanding Timer fails a
  /// `testWidgets` case). Tests only — nothing in the app calls this.
  @visibleForTesting
  void debugArmOwnedTimers() {
    _backfillTimer ??= Timer.periodic(_backfillInterval, (_) {});
    _alarmGraceTimer ??= Timer(const Duration(minutes: 5), () {});
    _workoutTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {});
  }

  /// Run start-up (guarded, exactly as the constructor fires it) so a test can
  /// drive the failure path. Tests only.
  @visibleForTesting
  Future<void> debugInit() => _init();

  /// Run the orphaned-live-workout reconcile directly. Tests only — in the app
  /// it is kicked unawaited from [_init].
  @visibleForTesting
  Future<void> debugReconcileOrphanedLiveWorkout() =>
      _reconcileOrphanedLiveWorkout();

  /// Run one 1 Hz live-workout tick without the timer. Tests only — the tick is
  /// where a stale heart rate would be billed into zone-seconds and strain.
  @visibleForTesting
  void debugTickWorkout() => _tickWorkout();

  @visibleForTesting
  Future<SyncReport> debugRunSyncBurst() => _runSyncBurst(kickFirst: true);

  /// Run the same retry loop the disconnect/supervisor callbacks start.
  @visibleForTesting
  Future<void> debugReconnect() => _reconnect();

  @visibleForTesting
  Future<void> debugPeriodicBackfill() => _runPeriodicBackfill();

  /// Feed a strap alarm-lifecycle event (56 set / 57–58 fired / 59 cleared)
  /// without going through the BLE event path. Tests only.
  @visibleForTesting
  void debugHandleAlarmEvent(int id) =>
      _handleAlarmEvent(id, DateTime.now().millisecondsSinceEpoch ~/ 1000);

  /// Push a just-saved low-battery threshold into the device-alert pipeline.
  /// DeviceAlerts restores its threshold once per process; without this a
  /// change made in Settings would not apply until the next restart.
  Future<void> refreshBatteryThreshold(NotificationPrefs prefs) async {
    _deviceAlerts.refreshThreshold();
  }

  /// Compute trigger: kick the DerivationEngine after data is persisted.
  /// [heavy]=false is the bounded light pass (TODAY when raw has reached today,
  /// else the latest pending day); [heavy]=true is the foreground finalize
  /// sweep. Best-effort + non-blocking — never throws into the BLE path.
  /// Refreshes the UI when results land so screens re-read the fresh derived rows.
  Future<void> _afterDrain({bool heavy = false}) async {
    try {
      // Refresh the UI after EACH day so Today/trends fill in as the sweep runs,
      // not only at the end (a multi-day backfill can be many days of work).
      await _derive.run(
        _profile,
        heavy: heavy,
        onDayDone: (day, index, total) async {
          if (day == todayLabel()) {
            // Today's row just changed. Screens re-read only on a revision
            // bump, and this pass bumped only at its end (a heavy pass runs
            // four days, up to a minute), so Today kept the morning's 0.0
            // strain while Day strain, read on open, showed the new value.
            _todayDerivedAt = DateTime.now();
            // Refresh the overnight freshness the moment today's
            // row lands, not only when the whole pass ends — a cancelled
            // background pass skipped it and Today kept saying "still being
            // worked out" about a night that had already committed.
            await ComputeFreshnessStore.refresh();
            bumpInsights();
          } else if (index == total || index == 1 || index % 3 == 0) {
            notifyListeners();
          }
        },
      );
      // A drain can bank band coverage and a day can have rolled over since the
      // last read — both change which source owns today's steps.
      unawaited(_refreshPhoneStepsToday());
      // The drain that triggered this pass may have landed the 1 Hz window of a
      // workout the app slept through, whose strain/calories were scored from
      // whatever few minutes the foreground tally saw (issue #206). Re-score
      // recent sessions against the substrate now that it is here, so the
      // workout LIST is corrected too and not just a detail screen someone
      // happens to open. Monotone and idempotent — see reconcileSessionScore.
      try {
        // Once per launch, give older workouts an honest calorie
        // basis (active where recalculable, otherwise kept and marked legacy)
        // BEFORE the re-score, so a gross older figure cannot win its
        // max rule. Later launches find nothing left and return at once.
        if (!_calorieBasisRepaired && repo != null) {
          _calorieBasisRepaired = true;
          final n = await repo!.repairSessionCalorieBasis();
          if (n > 0) _log('[derive] repaired calories on $n older session(s)');
        }
        final fixed = await repo?.rescoreRecentSessions() ?? 0;
        if (fixed > 0) {
          _log('[derive] rescored $fixed session(s) from substrate');
        }
      } catch (e) {
        _log('[derive] session rescore failed: $e');
      }
      await ComputeFreshnessStore.refresh();
      bumpInsights();
      notifyListeners(); // screens re-fetch from the derived store
      // A heavy finalize is where a freshly-closed sleep window + recovery for a
      // new physiological day lands — fire the "recovery ready" push off it.
      if (heavy) {
        unawaited(_maybeNotifyRecoveryReady());
        // Baseline-dirty rescan: new data may have shifted the rolling baseline,
        // so refresh baseline-dependent scalars (readiness/illness/stress) on
        // recent FINALIZED days. Cheap when the baseline is unchanged (a single
        // signature read). Best-effort — never throws into the BLE path.
        unawaited(
          _bestEffort('[derive] rescan failed', () async {
            final n = await _derive.rescanRecent(_profile);
            if (n > 0) {
              // A revision bump, not just notifyListeners: screens re-read
              // only on the revision, so a rescanned readiness stayed stale.
              bumpInsights();
              notifyListeners();
            }
          }),
        );
      }
      if (heavy) unawaited(_maybeReclaimDiskSpace());
    } on DeriveCancelled {
      // Stopped on purpose (backgrounded / wake expiring): the scheduler
      // requeues the job. Today's committed days already published per day.
      rethrow;
    } catch (e) {
      _log('[derive] post-drain failed: $e');
    }
  }

  bool _vacuumedThisLaunch = false;

  /// Give the FILESYSTEM back the pages the retention prune freed.
  ///
  /// Deleting rows only moves pages to SQLite's freelist; the file never
  /// shrinks below its all-time high-water mark, so an install that once let a
  /// substrate backlog build (or that went through v39's two shadow-copy
  /// migrations) keeps that size forever even though the space is unused. See
  /// [StorageRetentionStore.vacuumIfBloated] for why this is a one-off VACUUM
  /// and not `auto_vacuum`.
  ///
  /// A VACUUM rewrites the whole file under an exclusive lock and wants ~2× the
  /// file size free on disk, so it runs at exactly one moment: right after a
  /// FOREGROUND heavy derive, with no live session and nothing else in flight.
  /// Never on the sync/ACK path, never backgrounded, and at most once a launch
  /// — steady state has nothing left to reclaim on a second pass.
  Future<void> _maybeReclaimDiskSpace() async {
    if (_vacuumedThisLaunch || _disposed) return;
    if (_background || busy || _hasLiveConsumer) return;
    _vacuumedThisLaunch = true;
    // Out of disk, or another connection holds a lock: storage hygiene that
    // nothing user-facing depends on, and the next launch tries again.
    await _bestEffort('[db] vacuum skipped', () async {
      final freed = await StorageRetentionStore.vacuumIfBloated();
      if (freed > 0) {
        _log('[db] vacuum returned ${freed >> 20} MB to the filesystem');
      }
    });
  }

  /// Local push when a NEW physiological day's recovery lands (sleep window
  /// closed + recovery computed). Best-effort; fires at most once per day_id —
  /// the last-notified day is persisted so a relaunch/re-derive never re-fires.
  ///
  /// This is the user-need cadence hook from the derive-completion path: you
  /// wake into a new day and your recovery is ready.
  static const String _kLastRecoveryNotifDay = 'last_recovery_notif_day';
  Future<void> _maybeNotifyRecoveryReady() async {
    await _bestEffort('[notify] recovery-ready skipped', () async {
      final row = await DayResultStore.latest();
      if (row == null) return;
      final dayId = (row['day_id'] ?? row['date'])?.toString();
      if (dayId == null || dayId.isEmpty) return;
      final score = (row['readiness'] as num?)?.round();
      if (score == null) {
        return; // recovery not computed (no nocturnal HRV) → no fire
      }

      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_kLastRecoveryNotifDay) == dayId) {
        return; // already fired
      }

      // Sleep hours from the day's bundle accounting (tst), for the body copy.
      String slept = '';
      try {
        final payload = SeriesCodec.decodePayloadJson(
          (row['payload_json'] ?? '{}').toString(),
        );
        if (payload != null) {
          final acct = ((payload['sleep'] as Map?)?['accounting'] as Map?);
          final tstSec = ((acct?['value'] as Map?)?['tst_sec'] as num?)
              ?.toDouble();
          if (tstSec != null && tstSec > 0) {
            final m = (tstSec / 60).round();
            slept = ', slept ${m ~/ 60}h ${m % 60}m';
          }
        }
      } catch (_) {
        /* body just omits the slept-for clause */
      }

      // GUARD AFTER PRESENT. Writing _kLastRecoveryNotifDay before the emit
      // burned the once-per-day guard on an event that never reached the user:
      // a band syncing at 06:40 lands the new day's recovery inside the DEFAULT
      // 22:00–07:00 quiet window, emit drops it, and the guard then blocked
      // every retry for the rest of the day. emitOncePerDay consumes the guard
      // only on a real present, so the next derive pass after 07:00 fires it.
      final fired = await NotificationCenter.instance.emitOncePerDay(
        prefsKey: _kLastRecoveryNotifDay,
        dayId: dayId,
        e: NotificationEvent(
          dedupeKey: '$dayId:recovery_ready',
          category: NotifCategory.recovery,
          priority: NotifPriority.normal,
          title: 'Your recovery is ready',
          body: 'Recovery $score$slept.',
          date: dayId,
          // kRouteRecovery, NOT the bare /today: this event sat dead for
          // months because the recovery channel was one `classOf` dropped —
          // it is the route that re-sanctions it as a prompt (and
          // recoveryEnabled that mutes it).
          route: kRouteRecovery,
        ),
      );
      if (fired) {
        _log('[notify] recovery-ready fired for $dayId (score=$score)');
      }
    });
  }

  /// Foreground cadence pass. Wind-down + weekly recap are now REAL OS-scheduled
  /// notifications (see _ensureRemindersScheduled) so they fire even when the app
  /// is closed — we just re-assert that schedule here (cheap, idempotent, picks up
  /// any prefs change), then run the data-driven foreground nudges.
  ///
  /// Each step absorbs its own failure (reminders and the step goal log or
  /// swallow; the two checks run unawaited), so nothing here needs a guard.
  Future<void> runCadenceChecks() async {
    if (!isPaired) return;
    await _ensureRemindersScheduled();
    await _recordStepGoal();
    unawaited(_checkSchemaHealth()); // throttled internally to 24h
    // Staleness-escalation meta-layer: the SAME check the headless path
    // runs (shared cooldown via SharedPreferences, so foreground and
    // background never double-fire) — a foreground open is exactly when a
    // background wake-source failure streak should finally surface.
    // allowPermissionPrompt:true is correct HERE (unlike the headless
    // default) — runCadenceChecks only ever runs from an active foreground
    // scene (app.dart's didChangeAppLifecycleState), so this is a genuinely
    // contextual moment to ask, per Apple's notification guidance.
    unawaited(checkSyncStaleness(allowPermissionPrompt: true));
  }

  /// Re-assert the standing notification schedule (a settings switch that
  /// was just changed takes effect at once, not at the next resume).
  Future<void> refreshReminders() => _ensureRemindersScheduled();

  /// Record today as a step-goal day once today's measured steps cross the
  /// dated goal — what the movement streak counts. No notification.
  Future<void> _recordStepGoal() async {
    try {
      final date = todayLabel();
      final ledger = await StepGoals.read(
        initial: (user?['step_goal'] as num?)?.toInt(),
      );
      final goal = StepGoals.targetOn(ledger, date);
      final measured = await StepCoverageStore.resolvedStepsForDay(date);
      if (goal == null || goal <= 0 || measured.total < goal) return;
      await StepGoals.qualifying(initial: goal);
    } catch (_) {
      /* best-effort */
    }
  }

  /// True while a user-initiated full re-analysis is running (drives the button's
  /// spinner). Separate from the engine's internal coalescing flag.
  @override
  bool reanalyzing = false;

  /// Human-readable progress for the Re-analyze button, e.g. "Analyzing 3/12".
  /// Empty when idle. Updated per-day as the sweep advances.
  String reanalyzeProgress = '';

  /// User-initiated "Re-analyze data": force-derive EVERY day that has raw,
  /// ignoring the derived cursor, then refresh the UI. Returns the number of days
  /// derived (for a result message). Use when screens are empty despite stored raw.
  Future<int> reanalyzeAll() async {
    if (reanalyzing) return 0;
    reanalyzing = true;
    reanalyzeProgress = 'Analyzing…';
    notifyListeners();
    try {
      final n = await _derive.run(
        _profile,
        heavy: true,
        force: true,
        // Per-day callback: surface progress AND refresh the UI so each real day's
        // metrics appear as soon as it's derived (Today fills in one day at a time).
        onDayDone: (day, index, total) async {
          reanalyzeProgress = 'Analyzing $index/$total';
          if (index == total || index == 1 || index % 3 == 0) {
            notifyListeners();
          }
        },
      );
      await ComputeFreshnessStore.refresh();
      bumpInsights();
      return n;
    } catch (e) {
      _log('[derive] reanalyze failed: $e');
      return 0;
    } finally {
      reanalyzing = false;
      reanalyzeProgress = '';
      notifyListeners(); // screens re-read the derived store
    }
  }

  /// Debounced "new data stored" callback from the engine (continuous listening has
  /// no discrete sync end). The engine already coalesced the burst; we run a single
  /// LIGHT derive over the affected day(s).
  ///
  /// This is also THE reliable place to refresh `_lastRecTs` (the "last data"
  /// freshness banner reads it). `_runSyncBurst`'s own before/after frontier
  /// check can race the async commit — HISTORY_END's commit+ACK sometimes
  /// lands just after `engine.runSync()` already returned, so that
  /// checkpoint-based refresh can miss a burst entirely. This callback fires
  /// on EVERY successful persist path (foreground burst, background/headless
  /// drain, live-triggered store) after the write is durable, so it can't
  /// race it.
  void _onDataStored() {
    // Synchronously, before the async read below: this is the moment records
    // became durable, and it is the only path that sees every commit.
    _markSyncActivity();
    unawaited(() async {
      final recTsHw = await CursorStore.readInt('rec_ts_hw');
      if (recTsHw != null && recTsHw > (_lastRecTs ?? 0)) {
        _lastRecTs = recTsHw;
      }
      if (_disposed) return;
      notifyListeners();
      _deriveScheduler.markStoredData();
      _publishRecorded();
    }());
  }

  DateTime? _recordedPublishedAt;

  /// Newly committed band records are visible before calculation: the HR
  /// chart reads recorded minutes past the last calculated point, so tell the
  /// screens to re-read — at most once a minute, foreground only.
  void _publishRecorded() {
    if (_background || _disposed) return;
    final now = DateTime.now();
    final last = _recordedPublishedAt;
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _recordedPublishedAt = now;
    bumpInsights();
  }

  // Observe best-effort event writes without delaying alarm handling.
  // Headless capture reports write failures through its own logger too.
  void _onLiveEvent(int id, int ts, String hex) {
    unawaited(
      BandEventStore.insert(id, ts, hex).catchError((Object error) {
        _log('[event] persistence failed: $error');
      }),
    );
    _handleAlarmEvent(id, ts);
  }

  /// Why start-up failed, or null if it did not. Drives [AppRoute.failed].
  ///
  /// The message is whatever actually threw, verbatim. It is not translated
  /// into a friendlier guess: if the app does not know why it could not start,
  /// it says what it does know rather than inventing a cause.
  String? initError;

  /// The database had to be rebuilt on this launch — see [LocalDb.lastRebuild].
  /// Non-null means the old file is parked on disk and only what
  /// `salvaged` lists came back. The user has to be TOLD; a rebuild the user
  /// never hears about is indistinguishable from data quietly vanishing.
  DbRebuild? get dbRebuild => LocalDb.lastRebuild;

  bool _retryingInit = false;
  Future<void>? _initInFlight;
  // Match main.dart's existing startup bound. A native read can hang without
  // throwing; retry observes that same pending initialization, never a rival.
  static const _startupCeiling = Duration(seconds: 6);

  /// Run start-up again after [AppRoute.failed]. Every step in [_initSteps] is
  /// idempotent (prefs/DB reads, and `openSession` is guarded by `busy`), so a
  /// retry that partially succeeded before simply redoes it.
  Future<void> retryInit() async {
    if (initialized || _retryingInit) return;
    _retryingInit = true;
    initError = null;
    notifyListeners(); // back to the spinner while this runs
    try {
      await _init();
    } finally {
      _retryingInit = false;
    }
  }

  /// [_initSteps], with the guard that turns a start-up failure into a state
  /// the app can be in and get out of.
  ///
  /// This is fired UNAWAITED from the constructor, so before the guard any
  /// throw — a corrupt prefs blob, a DB read, the derive scheduler's job
  /// recovery — became an unhandled async error that skipped `initialized =
  /// true` and reached nothing but Crashlytics. The user got `AppRoute.loading`
  /// forever: a bare spinner with no timeout, no message and no retry, on every
  /// single launch. `main.dart` already wraps every OTHER start-up step exactly
  /// like this.
  Future<void> _init() async {
    final pending = _initInFlight ?? _initSteps();
    if (_initInFlight == null) {
      _initInFlight = pending;
      void clear() {
        if (identical(_initInFlight, pending)) _initInFlight = null;
      }

      unawaited(
        pending.then<void>(
          (_) => clear(),
          onError: (Object e, StackTrace s) => clear(),
        ),
      );
    }
    try {
      await pending.timeout(_startupCeiling);
    } catch (e) {
      _log('[init] FAILED: $e');
      // A throw AFTER `initialized` is a late, non-fatal step (the background
      // BLE arm at the tail) — the shell is already usable, so it must not
      // throw the user onto an error screen.
      if (!initialized) {
        initError = '$e';
        notifyListeners();
      }
    }
  }

  /// Whether this launch is the user opening the app or iOS waking it for
  /// Bluetooth, settled with UIKit before the session starts. The constructor
  /// reads Flutter's lifecycle, but a Bluetooth relaunch can arrive as
  /// `inactive`, which it treated as opened: overnight on 8 Oct each relaunch
  /// ran the full foreground session and calculation with the phone locked,
  /// about 20 times, until iOS stopped relaunching it. Only UIKit's
  /// `.background` flips it; a user launch is `inactive` then `active`.
  Future<void> _settleLaunchKind() async {
    final ios = await IosBleRestore.appState(isIOS: _runtimeIsIOS);
    final flutter = WidgetsBinding.instance.lifecycleState?.name ?? 'none';
    if (ios == 'background' && !_background) {
      _background = true;
      engine.setBackground(true);
      _deriveScheduler.setBackground(true);
    }
    _log(
      '[launch] ${_background ? "background" : "foreground"} '
      '(iOS state=${ios ?? "n/a"}, Flutter lifecycle=$flutter)',
    );
  }

  Future<void> _initSteps() async {
    // Settle background-versus-opened FIRST: the derive scheduler below arms
    // on init, and a Bluetooth relaunch must not start a pass in the seconds
    // before this was known.
    await _settleLaunchKind();
    await DayZoneStore.check('launch');
    paired = await PairedDevice.load();
    await _loadProfile();
    await NutritionDb.freezeCounting(await LocalDb.instance, goalKnown: true);
    await CalculationStore.hydrate();
    await ProfileHistory.record(user, user ?? {});
    await StepGoals.read(initial: (user?['step_goal'] as num?)?.toInt());
    await _refreshNightlyRhr();
    await _deriveScheduler.init();
    if ((await SleepNapStore.pendingDays()).isNotEmpty) {
      unawaited(reanalyzeForNapEdit().catchError((Object e) {}));
    }
    lastSynced = await DecodedStore.latestSample();
    // The true data-edge frontier is the `rec_ts_hw` sync cursor, NOT
    // DecodedStore.lastRecTs() (MAX(rec_ts) FROM decoded_onehz). decoded_onehz
    // only gets a row when a record decodes to the FULL 1 Hz shape
    // (R24-family); historical R10 "lite" records (hr-only, no accel/optical)
    // decode fine but land in `samples` instead — so on an R10-lite-heavy
    // backlog, decoded_onehz's max freezes while the strap is genuinely,
    // successfully syncing, and "last data" reads as stuck/stale. `rec_ts_hw`
    // advances for every record commitSyncBatch durably persists,
    // decoded_onehz-eligible or not, so it's the honest frontier (same one
    // RecordGate/backfill policies already trust).
    _lastRecTs = await CursorStore.readInt('rec_ts_hw') ?? lastSynced?.tsEpoch;
    await ComputeFreshnessStore.refresh();
    _savedAlarm = (await SharedPreferences.getInstance()).getInt('alarm_epoch');
    // DB integrity check — see _checkSchemaHealth doc. Best-effort, non-blocking.
    unawaited(_checkSchemaHealth());
    // Rehydrate/finalize any workout left `status='live'` by a killed previous
    // run (issue: "can't stop workout, only delete"). Best-effort, non-blocking.
    await _reconcileOrphanedLiveWorkout();
    if (_disposed) return;
    // A timed-out read may eventually recover. Its one pending initialization
    // now owns success too; a stale timeout must not keep the error route up.
    initError = null;
    initialized = true;
    notifyListeners();
    // Register the recurring wall-clock nudges as real OS-scheduled notifications
    // (wind-down, weekly recap) so they fire even when the app is closed.
    if (isPaired) unawaited(_ensureRemindersScheduled());
    // Not gated on pairing: an unpaired app still expires.
    unawaited(refreshSigningStatus());
    if (isPaired) {
      if (_background) {
        final generation = _reconnectGeneration;
        final band = paired!;
        _keepAlive = true;
        // Cold background startup is a connection owner too. A late result
        // after End/Forget/disposal must retire just like openSession/reconnect.
        bool current() =>
            !_disposed &&
            !_resetting &&
            _keepAlive &&
            _background &&
            generation == _reconnectGeneration &&
            paired?.remoteId == band.remoteId;
        _startReconnectSupervisor();
        if (_runtimeIsIOS) {
          IosBleRestore.foregroundActive = true;
          IosBleRestore.arm(band.remoteId, isIOS: _runtimeIsIOS);
        }
        _log('===== BACKGROUND SESSION START =====');
        try {
          await _ensureForegroundLease();
          if (!current()) return;
          final connected = await engine.connectToRemoteId(
            band.remoteId,
            generationHint: band.generation,
          );
          if (!current()) return;
          if (connected) {
            if (_runtimeIsIOS && !engine.liveEnabled) {
              // A background cold-launch connects with NO stream armed, and on
              // iOS zero inbound traffic can stall the suspended process's Dart
              // timers: the 1 Hz notification keeps it schedulable.
              unawaited(engine.enableLiveStreams());
            }
            _startBackfillTimer();
          } else {
            // Connect attempt didn't succeed on this background cold-launch —
            // fall back to the recovery arm so `foregroundActive` resets and
            // native re-arms a fresh pending connect. Without this, a single
            // failed connect here permanently wedges every future
            // restore-wake for this process's lifetime: foregroundActive was
            // already set true above, and it's the master gate on the native
            // wake handler (ios_ble_restore.dart) — stuck true with no live
            // connection means every subsequent wake silently no-ops forever,
            // and the only way back is the user manually opening the app.
            _log('[init] bg connect returned false — arming recovery');
            await _armRecovery();
          }
        } catch (e) {
          if (!current()) return;
          _log('[init] bg connect failed: $e — arming recovery');
          await _armRecovery();
        }
      } else {
        openSession();
      }
    }
    // The band owner is chosen; a wake queued before launch may now arrive.
    unawaited(IosBleRestore.announceReady(isIOS: _runtimeIsIOS));
  }

  /// Whether iOS itself says this process is in the background — a Bluetooth
  /// or background-task relaunch, not the user opening the app. The first
  /// frame must not start a foreground session for one of those.
  Future<bool> launchedInBackground() async =>
      _runtimeIsIOS &&
      await IosBleRestore.appState(isIOS: _runtimeIsIOS) == 'background';

  /// Poll [check] every 500ms until it's true or [timeout] elapses. Small and
  /// generic on purpose — currently only used for the Tasker pending-buzz
  /// handoff, which needs to wait for a real BLE connection rather than a
  /// fixed delay.
  @override
  Future<bool> _waitUntil(bool Function() check, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (!check()) {
      if (DateTime.now().isAfter(deadline)) return check();
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return true;
  }

  /// The installed signing profile's expiry (personal sideload only), as read
  /// on the last foreground pass. Null when not sideloaded or unreadable.
  DateTime? signingExpiry;

  /// Re-read the installed profile and re-arm the 48 h / 24 h warnings from
  /// it. Every foreground pass: a Sideloadly refresh replaces the profile, and
  /// warnings armed from the old one must move with it.
  ///
  /// Nothing here throws: an unreadable profile reads as null, and the alert
  /// cancel/schedule calls absorb a refused OS request.
  Future<void> refreshSigningStatus() async {
    final expiry = await readSigningExpiry();
    if (expiry != signingExpiry) {
      signingExpiry = expiry;
      notifyListeners();
    }
    await NotificationCenter.instance.scheduleSigningExpiryAlerts(expiry);
  }

  /// (Re)register standing scheduled reminders per the user's prefs. Idempotent;
  /// safe to call repeatedly (cancels + re-schedules). Best-effort.
  Future<void> _ensureRemindersScheduled() async {
    // The evening food question, independent of the rest.
    try {
      await FoodDayReminder.arm();
    } catch (_) {}
    try {
      final prefs = await NotificationPrefs.load();
      await NotificationCenter.instance.scheduleStandingReminders(
        prefs,
        weeklyFinding: prefs.remindersEnabled
            ? NotificationCenter.weeklyLookbackFinding(await _readRecentDays())
            : null,
      );
    } catch (e) {
      _log('[notify] schedule reminders skipped: $e');
    }
  }

  /// The crossday rollup's per-day `recent[]` rows ({date, rhr, unsettled,
  /// illness, anomaly, temp}) — the same rows `DerivationEngine` reads for the
  /// daily exception — that the weekly lookback summarizes. Empty when there
  /// is no rollup, which every consumer reads as an honest silence.
  Future<List<Map<String, dynamic>>> _readRecentDays() async {
    try {
      final cd = await MetricSeriesStore.baseline('crossday');
      final m = cd?['payload_json'];
      if (m is! String) return const [];
      final j = jsonDecode(m);
      if (j is! Map) return const [];
      final rawRecent = j['recent'];
      return [
        if (rawRecent is List)
          for (final r in rawRecent)
            if (r is Map) r.cast<String, dynamic>(),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Runs an optional step whose failure costs only itself: it is logged with
  /// [what] and the caller carries on.
  Future<void> _bestEffort(String what, Future<void> Function() body) async {
    try {
      await body();
    } catch (e) {
      _log('$what: $e');
    }
  }

  @override
  void _log(String line) {
    debugPrint('[Open-Woo] $line');
    FileLog.write(line);
    logLines.insert(0, line);
    if (logLines.length > 200) logLines.removeLast();
  }

  /// `DiagnosticsStore.schemaHealth()` (real `PRAGMA integrity_check` + schema
  /// presence check) was previously fully implemented but never called
  /// anywhere in the app — corruption or schema drift could accumulate
  /// silently forever with nothing to notice it. Wired here: once at
  /// startup, and at most once per [_schemaHealthCheckInterval] thereafter
  /// via the existing foreground cadence (runCadenceChecks) so it doesn't
  /// need its own timer infrastructure. Best-effort, never blocks boot.
  static const Duration _schemaHealthCheckInterval = Duration(hours: 24);
  DateTime? _lastSchemaHealthCheckAt;

  Future<void> _checkSchemaHealth({bool force = false}) async {
    final last = _lastSchemaHealthCheckAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < _schemaHealthCheckInterval) {
      return;
    }
    _lastSchemaHealthCheckAt = DateTime.now();
    await _bestEffort('[db] schemaHealth check skipped', () async {
      // The result is LOGGED, not stored: the field that used to hold it had
      // no reader, and a failing integrity check needs a human looking at the
      // log, not a widget nobody built.
      final health = await DiagnosticsStore.schemaHealth();
      if (health['ok'] != true) {
        _log('[db] schemaHealth FAILED: $health');
      }
    });
  }

  /// Say that the DURABLE data changed, so every screen reading it re-reads.
  ///
  /// Public because the writers are not all in here: the log-workout sheet
  /// writes a session, and an import writes days, sessions and journal rows.
  /// `notifyListeners` is NOT that signal — it also ticks at ~1 Hz with live
  /// HR, so screens listen to this instead and re-read only when something
  /// actually landed.
  /// Contract: call once after a workout session is durably
  /// added, edited, retimed or deleted, never before the write commits. Every
  /// open tab re-reads: Today, Train and Progress on [insightsRevision], Food's
  /// maintenance on the food revision.
  @override
  void publishSessionChange() {
    bumpInsights();
    NutritionDb.changed();
  }

  @override
  void bumpInsights() {
    runsChanged();
    if (_disposed) return;
    insightsRevision.value = insightsRevision.value + 1;
    if (initialized) {
      unawaited(_recordStepGoal()); // absorbs its own failure
    }
  }

  /// Called when the app goes to the background.
  ///
  /// iOS keeps an app alive in the background ONLY while it holds an active BLE
  /// connection with a subscribed characteristic (UIBackgroundModes: bluetooth-central).
  /// So we DELIBERATELY keep the live connection + streams up here instead of
  /// disconnecting — the band keeps pushing notifications, iOS resumes us per
  /// notification, and the local drain continues continuously.
  ///
  /// We still own the band, so the restore central must NOT arm a competing connect.
  /// `BleRestoreManager` is armed only as a RECOVERY path if the connection actually
  /// drops (band out of range / app jettisoned) — see [_onEngineState] / [_armRecovery].
  ///
  /// Null keeps the original host reads; the override exercises iOS IPC in tests.
  Future<void> pauseForBackground({bool? isIOS}) async {
    _background = true;
    // Persist the route recorder's buffered tail now: a backgrounded process is
    // the first one jetsam reclaims, and the buffer would go with it.
    final rt = _routeTracker;
    if (rt != null) unawaited(rt.flush());
    engine.setBackground(true);
    // Defer derivation while backgrounded — running the heavy derive pass on a
    // short background BLE wake gets the app killed (iOS CPU watchdog / jetsam).
    // Capture keeps running; queued derive jobs drain on foreground return.
    _deriveScheduler.setBackground(true);
    if (!(isIOS ?? _runtimeIsIOS)) return;
    if (engine.isConnected) {
      IosBleRestore.foregroundActive =
          true; // "app owns the band" — don't let restore compete
      await IosBleRestore.setOwnsBand(true, isIOS: isIOS ?? _runtimeIsIOS);
      _log(
        'Backgrounded — holding live connection for continuous background capture',
      );
    } else {
      // No live connection to hold — fall back to the restore path so iOS relaunches us
      // when the band reappears.
      await _armRecovery(isIOS: isIOS);
      _log('Backgrounded — no live connection; armed iOS restore recovery');
    }
  }

  /// True while some foreground feature is actively consuming the live streams
  /// (the workout coach).
  bool get _hasLiveConsumer => activeWorkout != null;

  /// iOS recovery: release the band to the native restore central's no-timeout pending
  /// connect so the OS relaunches us when the band is reachable again.
  ///
  /// Uses [IosBleRestore.armRecoveryNow] — ONE native round trip — rather than a
  /// separately-awaited `setOwnsBand(false)` + `arm(...)` pair. The two-call form
  /// left a real window: if the process got suspended between the two awaits, we
  /// could land with `appOwnsBand == false` (app no longer holding the band) but
  /// nothing armed to replace it — i.e. NOTHING left watching for the band at all,
  /// which is indistinguishable from "never tries to reconnect" from the outside.
  @override
  Future<void> _armRecovery({bool? isIOS}) async {
    if (!(isIOS ?? _runtimeIsIOS) || paired == null) return;
    await IosBleRestore.armRecoveryNow(
      paired!.remoteId,
      isIOS: isIOS ?? _runtimeIsIOS,
    );
  }

  // Historical records only; live frames are never persisted. Writes the raw
  // record and its decoded sample when there is one.
  Future<void> _onRecord(Sample? sample, RawRecord raw) async {
    await DecodedStore.insert(raw, sample);
    final ts = raw.recTs ?? sample?.tsEpoch;
    if (ts != null && ts > 0 && ts > (_lastRecTs ?? 0)) {
      _lastRecTs = ts;
      if (!_disposed) notifyListeners();
    }
  }

  /// "Charge it now or lose tonight" — the one battery warning that is about
  /// DATA rather than about the battery.
  ///
  /// A band that dies at 03:00 costs the whole night: no nocturnal HRV, no
  /// stages, no recovery score in the morning, and a hole in the rolling
  /// baselines that quietly degrades baseline-relative metrics for days. The
  /// band has been reporting battery every few minutes and we have been
  /// persisting it all along, so the drain rate needed to see this coming was
  /// already on disk.
  ///
  /// Deliberately conservative. It fires only in the evening run-up to bedtime
  /// (while there is still time to act), only when the projection actually
  /// lands under the reserve, and never on an abstention — an unknown rate must
  /// stay silent, because the user can always read the battery number
  /// themselves and a false "you're fine" is worse than no message at all.
  Future<void> _maybeWarnOvernightBattery() async {
    try {
      final now = DateTime.now();
      final last = _lastBatteryForecastAt;
      if (last != null && now.difference(last) < const Duration(minutes: 15)) {
        return;
      }
      // Clock-only pre-gate: this runs off _onEngineState, which fires ~1 Hz
      // during live HR — and the 15-min stamp above is (deliberately) written
      // only once the evening-window check passes, so outside the window every
      // tick fell through to the prefs load below. One check per wall-clock
      // minute is plenty; the first tick of a minute still runs the full path,
      // so the first evening forecast is delayed by <1 min at most.
      final gateMin = now.hour * 60 + now.minute;
      if (gateMin == _lastForecastGateMin) return;
      _lastForecastGateMin = gateMin;

      final prefs = await NotificationPrefs.load();
      final nowMin = now.hour * 60 + now.minute;
      if (!BatteryForecaster.inEveningWindow(nowMin, prefs.quietStartMin)) {
        return;
      }
      // Stamped only once the cheap checks have PASSED, so the throttle governs
      // the expensive work (a few hundred rows off `band_battery`) rather than
      // the clock check. Stamping earlier meant a tick that arrived just before
      // the evening window opened would push the first real forecast back by up
      // to another 15 minutes for no reason.
      _lastBatteryForecastAt = now;

      final rows = await BandBatteryStore.recentSamples(limit: 400);
      final samples = <BatterySample>[
        for (final r in rows)
          if (r['battery_pct'] != null && r['ts'] != null)
            BatterySample(
              tsSec: (r['ts'] as num).toInt(),
              pct: (r['battery_pct'] as num).toDouble(),
              charging: (r['charging'] as num?)?.toInt() == 1,
            ),
      ];

      const forecaster = BatteryForecaster();
      final wakeAt = BatteryForecaster.nextWakeTime(now, prefs.quietEndMin);
      final f = forecaster.forecast(samples: samples, now: now, wakeAt: wakeAt);
      if (!forecaster.willNotSurvive(f)) return;

      final day = todayLabel(now);
      await NotificationCenter.instance.emit(
        NotificationEvent(
          dedupeKey: '$day:battery_overnight',
          category: NotifCategory.device,
          title: 'Charge your strap before bed',
          body: BatteryForecaster.describe(f, wakeAt: wakeAt),
          date: day,
          route: '/profile',
        ),
        // This runs off the BLE state pipeline, which is headless on both
        // platforms — the same reason DeviceAlerts' sink passes false. An OS
        // authorization prompt with no foreground scene to show it in is a
        // prompt the user never sees and cannot answer.
        allowPermissionPrompt: false,
      );
    } catch (e) {
      // A forecast is a nicety; it must never take down the state update that
      // carries the actual band data.
      _log('[battery-forecast] skipped: $e');
    }
  }

  /// The last readings the live stream delivered, newest last.
  ///
  /// Lives here rather than in the widget that draws it: `lib/ui2` is
  /// presentation, and a `Timer.periodic` inside a card is both a design-system
  /// violation (see the ungated-Duration rule) and a trace that resets every
  /// time the screen is opened. The engine already pushes state at about 1 Hz
  /// while streaming, so appending here is the natural sampling point.
  static const int liveHrTraceMax = 90;
  final List<int> _liveHrTrace = [];
  List<int> get liveHrTrace => List.unmodifiable(_liveHrTrace);
  int? _liveHrTraceAt;

  /// Bumped on every appended sample. A `select` on the trace's LENGTH stops
  /// firing the moment the buffer is full — length is pinned at
  /// [liveHrTraceMax] from then on — so a card watching length would draw the
  /// first 90 readings and then freeze while the numbers kept arriving. This is
  /// the thing that actually changes.
  int liveHrTraceRev = 0;

  void _onEngineState(DeviceState s) {
    // One sample per DELIVERED reading. Keyed on the stamp, not the value, or a
    // steady 60 bpm would record a single point and the trace would flatline
    // for reasons that have nothing to do with the heart.
    final hr = s.liveHr, at = s.liveHrAt;
    if (hr != null && hr > 0 && at != null && at != _liveHrTraceAt) {
      _liveHrTraceAt = at;
      _liveHrTrace.add(hr);
      if (_liveHrTrace.length > liveHrTraceMax) _liveHrTrace.removeAt(0);
      liveHrTraceRev++;
    }
    // Bank the name the moment the band says it, so it survives the
    // disconnect. Written through `cleanDeviceLabel` for the same reason the
    // BLE side reads through it: a garbled response must never become the
    // remembered name. Change-gated on the RAW value first (same pattern as
    // _widgetBattName below): this handler fires ~1 Hz during live HR, and
    // cleanDeviceLabel's regex work per tick is pure waste when the name
    // hasn't moved.
    // WHICH band this is, the moment the link says so — service discovery is
    // the only place it is ever known, and `_persistPaired` runs before any
    // session exists. Without this `device.adapter_id` (schema 49) is
    // structurally blank for everyone who paired once, and every per-family
    // metric abstains for a reason that is our bookkeeping, not the band's.
    // Change-gated: this handler fires ~1 Hz during live HR.
    if (s.generation != null && s.generation != _lastSeenGeneration) {
      _lastSeenGeneration = s.generation;
      unawaited(DeviceStore.upsert(adapterId: s.generation));
    }
    if (s.strapName != _lastSeenStrapNameRaw) {
      _lastSeenStrapNameRaw = s.strapName;
      final nm = cleanDeviceLabel(s.strapName);
      if (nm != null && nm != Prefs.getString(_AlarmOps._kStrapName, '')) {
        Prefs.setString(_AlarmOps._kStrapName, nm);
      }
    }
    // Battery-low / charging OS notifications (edge-triggered + de-duped inside).
    _deviceAlerts.onDeviceState(
      batteryPct: s.batteryPct,
      charging: s.charging,
      chargingTs: s.chargingTs,
    );
    final roundedPct = s.batteryPct?.round();
    if (roundedPct != _storedBatteryPct ||
        s.charging != _storedBatteryCharging ||
        s.wristOn != _storedBatteryWristOn) {
      _storedBatteryPct = roundedPct;
      _storedBatteryCharging = s.charging;
      _storedBatteryWristOn = s.wristOn;
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      unawaited(
        BandBatteryStore.insertSample(
              ts: nowSec,
              batteryPct: roundedPct?.toDouble(),
              charging: s.charging,
              wristOn: s.wristOn,
              source: 'device_state',
            )
            .then((_) {
              if (!_disposed) batteryRevision.value++;
            })
            .catchError((Object e) {
              _log('[battery] sample could not save: $e');
            }),
      );
    }
    // A fresh battery reading is exactly when the overnight forecast is worth
    // re-running — and only then, so this costs nothing on idle ticks.
    unawaited(_maybeWarnOvernightBattery());
    // Heal a stale/garbled persisted serial: once the band reports a clean serial
    // (HELLO body, fixed offset), persist it so the disconnected display stops
    // showing any old "?*" junk left by a previous build. HEAL ONLY — see
    // [healedPairing]: this must never CREATE a pairing.
    final healed = healedPairing(paired, s.serial);
    if (healed != null) {
      paired = healed;
      unawaited(
        PairedDevice.save(
          healed.remoteId,
          healed.serial,
          generation: s.generation,
        ),
      );
    }
    // Pin the discovered generation onto the pairing record (HEAL ONLY — same
    // rule as the serial above: never CREATE a pairing here). A known-device
    // reconnect skips scanning, and the official gen5 connect order differs
    // before discovery, so the next connect needs this persisted hint.
    final p = paired;
    if (p != null &&
        (s.generation == 'gen4' || s.generation == 'gen5') &&
        s.generation != p.generation) {
      paired = PairedDevice(p.remoteId, p.serial, generation: s.generation);
      unawaited(
        PairedDevice.save(p.remoteId, p.serial, generation: s.generation),
      );
    }
    if (_prevConn != 'disconnected' && s.connection == 'disconnected') {
      // A new connection is a new live-HR session: without this the trace
      // buffer spliced readings from before the drop (or from a previously
      // paired band) onto the next session's chart as one continuous line.
      if (_liveHrTrace.isNotEmpty) {
        _liveHrTrace.clear();
        _liveHrTraceAt = null;
        liveHrTraceRev++;
      }
      if (_keepAlive && isPaired && !_reconnecting) {
        _log('Connection dropped — reconnecting…');
        _stopBackfillTimer();
        if (_background) {
          // Backgrounded: arm the OS-durable restore path FIRST and wait for it to
          // confirm-armed before spending any Dart cycles on the in-process retry —
          // the restore central's no-timeout pending connect is the only piece of
          // this that survives a full process suspension, so it must land before we
          // risk `_reconnect()`'s own delay/backoff getting cut off mid-flight (that
          // loop needs the Dart run loop to keep being scheduled; the armed native
          // connect does not). Still fire-and-forget from the caller's perspective —
          // `_onEngineState` itself stays synchronous.
          unawaited(_armRecovery().then((_) => _reconnect()));
        } else {
          _reconnect();
        }
      } else {
        _releaseForegroundLease();
      }
    }
    _prevConn = s.connection;
    notifyListeners();
  }
}
