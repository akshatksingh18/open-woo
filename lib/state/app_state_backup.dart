part of 'app_state.dart';

/// Automatic and manual backups: the cadence, the last run and its failure or
/// warning, the backup passphrase, and the due check, split out of [AppState]
/// by concern.
mixin _BackupOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  void _log(String line);

  // ── automatic backup ────────────────────────────────────────────────────────

  BackupCadence get backupCadence =>
      BackupCadence.fromName(Prefs.getString(Prefs.backupCadence, ''));

  DateTime? get lastBackupAt {
    final ms = Prefs.getInt(Prefs.backupLastRunMs, 0);
    return ms == 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Why the most recent automatic/manual backup attempt failed, or null when
  /// it succeeded (or none has run). Persisted so the Status screen can say
  /// "the last one failed" on a later launch instead of only the last success.
  String? get lastBackupError {
    final e = Prefs.getString(Prefs.backupLastError, '');
    return e.isEmpty ? null : e;
  }

  /// Whether a backup passphrase is stored in the keychain. Null until the
  /// first read lands; refreshed by [refreshBackupPassphraseState].
  bool? hasBackupPassphrase;

  Future<void> refreshBackupPassphraseState() async {
    final has = await BackupPassphrase.read() != null;
    if (has == hasBackupPassphrase) return;
    hasBackupPassphrase = has;
    notifyListeners();
  }

  /// Store the passphrase automatic backups are sealed with. Returns false
  /// when the keychain refused it. Older backups keep the passphrase they were
  /// sealed with; this only changes the next one.
  Future<bool> setBackupPassphrase(String passphrase) async {
    final ok = await BackupPassphrase.write(passphrase);
    hasBackupPassphrase = ok || hasBackupPassphrase == true;
    notifyListeners();
    return ok;
  }

  /// Change the cadence. Switching it ON takes a backup immediately rather
  /// than waiting for the interval — otherwise nothing visible happens and the
  /// setting looks broken.
  Future<BackupOutcome?> setBackupCadence(BackupCadence cadence) async {
    await Prefs.saveValues({Prefs.backupCadence: cadence.name});
    notifyListeners();
    if (cadence != BackupCadence.off) return runBackupNow();
    return null;
  }

  Future<void> _markBackupRun(DateTime when) =>
      Prefs.saveValues({Prefs.backupLastRunMs: when.millisecondsSinceEpoch});

  String? lastBackupWarning;

  /// Persist the last attempt's result: cleared on success, the reason on
  /// failure. A skipped (not due) run changes nothing.
  Future<BackupOutcome> _recordBackupOutcome(BackupOutcome outcome) async {
    if (outcome.skipped) return outcome;
    var reported = outcome;
    try {
      await Prefs.saveValues({
        Prefs.backupLastError: outcome.succeeded
            ? ''
            : (outcome.error ?? 'unknown error'),
      });
    } catch (_) {
      reported = reported.withWarning(
        'The backup status could not be saved. Check the backup folder and retry.',
      );
    }
    lastBackupWarning = reported.warning;
    notifyListeners();
    return reported;
  }

  /// Take one now, whatever the schedule says. Returns what happened so the
  /// caller can say so — a backup that silently did not happen is the failure
  /// this feature exists to prevent.
  Future<BackupOutcome> runBackupNow() async {
    final outcome = await runBackup(
      passphrase: BackupPassphrase.read,
      markRun: _markBackupRun,
    );
    return _recordBackupOutcome(outcome);
  }

  /// Foreground hook. Silent unless it actually writes something.
  ///
  /// The timestamp is read and written INSIDE the backup lock, via these
  /// callbacks — reading it here and passing the value in would let a second
  /// resume decide against a stale timestamp while the first backup was still
  /// finishing, and start a duplicate export.
  Future<void> runBackupIfDue() async {
    if (backupCadence == BackupCadence.off) return;
    // Guarded: this is fired with `unawaited` from the resume hook, and
    // `markRun` notifies listeners — which throws if the state was disposed
    // during a long export, surfacing as an unhandled async error.
    try {
      await _runBackupIfDue();
    } catch (e) {
      _log('Backup failed: $e');
    }
  }

  Future<void> _runBackupIfDue() async {
    final outcome = await backup.runBackupIfDue(
      // Re-read inside the lock, not captured here: a call that waits behind a
      // running export would otherwise act on the setting as it was when it
      // queued, and someone who switched backup off in the meantime would
      // still get a copy of their health data written after disabling it.
      cadence: () => backupCadence,
      lastRun: () => lastBackupAt,
      markRun: _markBackupRun,
      passphrase: BackupPassphrase.read,
    );
    await _recordBackupOutcome(outcome);
    if (outcome.error != null) _log('Backup failed: ${outcome.error}');
  }
}
