part of 'app_state.dart';

/// Sign-out and reset all data: clearing the local profile and pairing, and the
/// guarded whole-database reset with the work it finishes outside the database,
/// split out of [AppState] by concern.
mixin _ResetOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  set _resetting(bool value);
  PhoneCadence get _phoneCadence;
  Future<void> _cancelActiveWorkoutTeardown();
  DerivationEngine get _derive;
  DeriveScheduler get _deriveScheduler;
  abstract Future<void>? _movementRead;
  set _onboardChoice(String? value);
  abstract Future<void>? _overridePass;
  set _overrideRederivePending(bool value);
  set _phoneStepsDay(String? value);
  abstract Future<int>? _phoneSync;
  abstract Future<void> _profileWrite;
  set _savedAlarm(int? value);
  void _startCadence();
  abstract Future<void>? _workoutStartWrite;
  abstract Future<void>? _workoutStopWrite;
  abstract LiveWorkoutState? activeWorkout;
  abstract bool? hasBackupPassphrase;
  abstract String? lastBackupWarning;
  abstract bool phoneStepsEnabled;
  abstract int phoneStepsToday;
  void publishSessionChange();
  Future<void> unpair();
  abstract Map<String, dynamic>? user;

  /// Clear the local profile + unpair the band (the former "sign out", now purely
  /// local — there is no session to end).
  ///
  /// This is the PROFILE half only. "Reset all data" is [resetAllData], which
  /// calls this last; do not use this one for a destructive user action.
  Future<void> signOut() async {
    await Prefs.saveValues({
      AppState._kProfile: null,
      AppState._kOnboard: null,
    });
    _onboardChoice = null;
    user = null;
    autoCountKcalGoal = null;
    await unpair();
  }

  Future<void>? _resetJob;
  Future<void> resetAllData() {
    final pending = _resetJob;
    if (pending != null) return pending;
    final job = _runResetAllData();
    _resetJob = job;
    return job.whenComplete(() => _resetJob = null);
  }

  Future<void> _runResetAllData() async {
    _resetting = true;
    _overrideRederivePending = false;
    _deriveScheduler.suspendForReset(true);
    try {
      await backup.withoutBackupsDuringReset(() async {
        // Stop capture before wiping; any final committed burst is included in
        // the wipe. Never change the capture commit-before-ACK contract.
        await unpair();
        phoneStepsEnabled = false;
        _phoneCadence.stop();
        // A failed prior save still has to settle, but must not prevent the
        // user deleting everything afterwards.
        Future<void> settle(Future<dynamic>? pending) async {
          try {
            await pending;
          } catch (_) {}
        }

        await Future.wait([
          settle(_phoneSync),
          settle(_profileWrite),
          settle(_movementRead),
          settle(_workoutStartWrite),
          settle(_workoutStopWrite),
          settle(_overridePass),
        ]);
        while (_derive.running || _deriveScheduler.running) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await _resetAllData();
      });
    } finally {
      _resetting = false;
      _deriveScheduler.suspendForReset(false);
    }
  }

  Future<void> _resetAllData() async {
    // 1 · a workout still recording is stopped first, so no timer, route or
    // clock writes into the wiped store afterwards.
    if (activeWorkout != null) await _cancelActiveWorkoutTeardown();

    // 3 · every row in every table (see LocalDb.wipeAll for why it is not a
    // hand-written table list, and for the sync_cursor decision).
    await LocalDb.wipeAll(afterWipe: _finishResetOutsideDatabase);
  }

  // Keep readers behind the reset gate until the complete preference namespace
  // is cleared too; a legacy mirror must not heal a deleted database row.
  Future<void> _finishResetOutsideDatabase() async {
    publishSessionChange();

    // Surfaces outside the database that were still showing it.
    await NotificationService.instance.cancelAll();
    // The set log's in-memory owner of the forgotten-workout ask.
    LiftReminders.loggingSessions.clear();
    // Pushups' Home watch, its Home point and its action inbox.
    await Pushups.reset();
    await BackupPassphrase.clear();
    hasBackupPassphrase = false;
    lastBackupWarning = null;

    // 4 · the whole preference namespace, not a remembered subset — same
    // reason as wipeAll. A fresh install is the state being restored, and a
    // fresh install has no preferences. The install id regenerates on the next
    // launch, which is the point: the old anonymous id must not follow the
    // user through a "delete everything".
    await Prefs.clearAll();
    _savedAlarm = null;

    // 5 · the in-memory mirrors of what we just deleted. These are plain
    // fields, restored only by the profile load at launch, so leaving them
    // alone kept both features RUNNING against the wiped database for the rest
    // of the session — a re-pair without a relaunch would find phone steps
    // still on, which is not "a fresh install".
    phoneStepsEnabled = false;
    _startCadence();
    phoneStepsToday = 0;
    _phoneStepsDay = null;

    await signOut();
  }
}
