part of 'app_state.dart';

/// Data imports: a NOOP raw CSV, an Edge backup and a vendor export, each landed
/// and then re-derived, split out of [AppState] by concern.
mixin _ImportOps on ChangeNotifier {
  // Members this concern uses from [AppState].
  DerivationEngine get _derive;
  Profile get _profile;
  void bumpInsights();
  void publishSessionChange();

  // ── data imports (NOOP raw CSV / Edge backup / vendor export) ────────────────
  // Reachable from onboarding (welcome.dart) AND from Settings › Your data
  // (ui2/profile/data.dart) — both go through `runImport`, so there is one
  // router. Each runs against the engine + local profile, then notifies so
  // every screen re-reads the freshly imported days. None of them overwrites a
  // day the band measured (DayProvenanceStore.isMeasured).

  /// NOOP raw-sensor CSV → FULL 1 Hz re-derivation (memory-bounded streaming).
  Future<int> importNoopCsv(
    String path, {
    void Function(int days)? onProgress,
  }) async {
    final res = await NoopImporter.importFile(
      path,
      _profile,
      _derive,
      onProgress: onProgress,
    );
    lastNoopImport = res;
    // The rows are durable — tell the screens that read them. Without this an
    // import landed days, sessions and journal rows into a database every live
    // tab had already finished reading, and the only way to see them was to
    // relaunch the app.
    publishSessionChange();
    notifyListeners();
    return res.days;
  }

  /// The most recent NOOP import, so the import screen can report what the
  /// source cost us — days it presented out of order were folded in as context
  /// for the following day but never derived, and "imported N days" alone would
  /// hide that.
  NoopImportResult? lastNoopImport;

  /// The most recent vendor-CSV import, for the same reason [lastNoopImport]
  /// exists: the workouts it wrote and the days it refused to overwrite are
  /// not in the day count, and "0 days imported" alone reported an import that
  /// landed sixty sessions as a no-op.
  VendorImportResult? lastVendorImport;

  /// vendor export CSV(s) → derived-snapshot days (+ workouts). BETA.
  Future<int> importVendorCsvs(
    List<String> paths, {
    void Function(int days)? onProgress,
  }) async {
    final res = await VendorImporter.importFiles(
      paths,
      engine: _derive,
      profile: _profile,
      onProgress: onProgress,
    );
    lastVendorImport = res;
    publishSessionChange(); // imported sessions must reach Food too
    notifyListeners();
    return res.days;
  }

  /// Another device's exported Open-Woo DB (.db) → merge into the local store.
  /// Returns total rows copied across tables.
  /// Set when an import landed its rows but the rollup rebuild after it threw.
  /// The days are in the database and the summaries built from them are not, so
  /// reporting only the row count would claim a success the user does not have.
  String? importRollupError;

  /// Rows the last [importEdgeBackup] wrote, every table (food, body, lifts,
  /// workouts…), so a backup with no scored days still reports what landed.
  int lastImportRecords = 0;

  Future<int> importEdgeBackup(String path) async {
    importRollupError = null;
    lastImportRecords = 0;
    // Gzipped auto-backups (`.db.gz`) are inflated INSIDE
    // BackupImportStore.importFromFile — do not add it back here. Its inflate
    // checks the gzip trailer, so a truncated backup fails loudly;
    // `gzip.decoder` returns partial output without raising and would restore
    // short while reporting success.
    final Map<String, int> counts;
    try {
      counts = await BackupImportStore.importFromFile(path);
    } on DbImportException catch (e) {
      lastImportRecords = e.records;
      if (e.records > 0) {
        publishSessionChange();
        NutritionDb.changed();
        importRollupError =
            'Restore stopped after committed rows. Retry the backup, then rebuild if needed.';
        bumpInsights();
        notifyListeners();
      }
      rethrow;
    }
    lastImportRecords = counts.entries
        .where((e) => !e.key.startsWith('_'))
        .fold(0, (a, e) => a + e.value);
    publishSessionChange(); // committed restore, even if rollup rebuilding fails
    NutritionDb.changed();
    // Imported rows include derived day_result/metric_series → refresh rollups.
    try {
      await _derive.finalizeImport(_profile);
    } catch (e) {
      importRollupError = '$e';
    }
    bumpInsights(); // see importNoopCsv — imported rows have to reach the tabs
    notifyListeners();
    // DAYS, not rows. `_days` is a distinct day_id count taken from the source
    // file; the caller reports "N days imported" and a row total is not that.
    return counts['_days'] ?? 0;
  }
}
