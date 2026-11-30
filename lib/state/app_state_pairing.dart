part of 'app_state.dart';

/// Pairing: scanning for a band, the iOS accessory-setup flow, persisting the
/// paired band and unpairing, split out of [AppState] by concern.
mixin _PairingOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  set _keepAlive(bool value);
  set _lastSeenGeneration(String? value);
  set _lastSeenStrapNameRaw(String? value);
  void _releaseForegroundLease();
  bool get _runtimeIsIOS;
  void _stopBackfillTimer();
  void _stopReconnectSupervisor();
  DeviceState get device;
  BleEngine get engine;
  Future<void> openSession();
  abstract PairedDevice? paired;

  // ── pairing (LOCAL only) ────────────────────────────────────────────────────
  Future<BluetoothDevice?> scanForBand() => engine.scan();

  /// True on iOS 18+, where pairing must go through the AccessorySetupKit picker so
  /// the band is provisioned for iOS-26 background relaunch (TN3115). False on
  /// iOS < 18 and test hosts — those use the service-filtered scan flow ([scanForBand]/[pairWith]).
  Future<bool> accessorySetupSupported() => AccessorySetup.isSupported();

  /// iOS 18+ pairing: show the ASK picker, persist the provisioned band by its
  /// CoreBluetooth UUID (== flutter_blue_plus remoteId), then open the session. Throws
  /// if the user cancels or no accessory is provisioned. The picker is skipped (returns
  /// the known id) if a band is already provisioned via ASK.
  Future<void> pairViaAccessorySetup({String? serial}) async {
    final remoteId = await AccessorySetup.showPicker();
    // CRITICAL ORDERING: the ASK picker has now provisioned the accessory. Only NOW is it
    // safe for the native restore central (BleRestoreManager) to exist — it was deferred
    // at launch on a fresh install so showPicker could run with no CBCentralManager alive.
    // Create it here, BEFORE _persistPaired → openSession touches flutter_blue_plus.
    await IosBleRestore.provisioned(remoteId);
    await _persistPaired(remoteId, serial);
  }

  Future<void> pairWith(BluetoothDevice d, {String? serial}) async {
    await _persistPaired(d.remoteId.str, serial);
  }

  Future<void> _persistPaired(String remoteId, String? serial) async {
    // Which band this is, if the link has already said. Passed HERE and not at
    // the two call sites (`pairWith`, `pairViaAccessorySetup`) so neither can
    // forget it — and COALESCE'd inside `DeviceStore.upsert`, so a null leaves
    // whatever the row already knows.
    //
    // It is null on a FIRST pair, always: `DeviceState.generation` is only set
    // at service discovery and pairing runs before any session exists. That is
    // why `_onEngineState` stamps it too — this line alone would leave
    // `device.adapter_id` blank on every install that pairs once and never
    // re-pairs.
    await PairedDevice.save(
      remoteId,
      serial ?? device.serial,
      generation: device.generation,
    );
    paired = await PairedDevice.load();
    // Now that there's a band to alert about, ask for notification permission
    // (a natural moment; battery/charging alerts depend on it). Best-effort.
    unawaited(NotificationService.instance.ensurePermission());
    notifyListeners();
    await openSession();
  }

  Future<void> unpair() async {
    _keepAlive = false;
    BandOwnership.markForegroundIntent(false);
    _stopBackfillTimer();
    _stopReconnectSupervisor();
    IosBleRestore.foregroundActive = false;
    await IosBleRestore.disarm(isIOS: _runtimeIsIOS);
    // Deprovision the ASK accessory (iOS 18+) so a future pair re-shows the picker and
    // re-establishes iOS-26 relaunch eligibility. No-op on iOS < 18.
    await AccessorySetup.removeAll();
    await engine.disconnect();
    _releaseForegroundLease();
    await PairedDevice.clear();
    // Everything the old band told us about itself. The engine's DeviceState
    // lives as long as the process and the persisted strap name outlives even
    // that, so without both of these a re-pair — with a DIFFERENT band —
    // inherits the forgotten one's name, serial, generation and bond verdicts.
    device.reset();
    Prefs.setString(_AlarmOps._kStrapName, '');
    // AND THE CHANGE GATES THAT GUARD WHAT THOSE TWO LINES JUST CLEARED. Both
    // are per-tick caches in [_onEngineState], and both compare against the
    // OLD band: pair a second band that reports the same generation and the
    // `device.adapter_id` write is skipped, leaving the new pairing's adapter
    // structurally blank (schema 49) and every per-family metric abstaining for
    // a reason that is our bookkeeping. Same for a same-named band and the
    // strap-name pref this method just emptied.
    _lastSeenGeneration = null;
    _lastSeenStrapNameRaw = null;
    paired = null;
    notifyListeners();
  }
}
