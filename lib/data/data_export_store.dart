part of 'db.dart';

/// Export and per-day data management: the whole-database snapshot, the Data
/// screen's day list, the selected-days export and the selected-days delete,
/// split out of [LocalDb] by concern.
abstract final class DataExportStore {
  /// Write a consistent, compacted snapshot of the DB to a temp file for export.
  /// Uses `VACUUM INTO` (NOT a raw file copy) so the snapshot is transactionally
  /// consistent — a plain copy of a live SQLite file can produce torn pages
  /// (a corrupt export). VACUUM INTO also defragments, so the file is small.
  static Future<String> copy() async {
    await WorkoutClock.flushWrites();
    final db = await LocalDb.instance;
    final tmp = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final dest = p.join(tmp.path, 'openwoo_export_$stamp.db');
    final f = File(dest);
    if (await f.exists()) await f.delete(); // VACUUM INTO requires a fresh path
    await db.execute('VACUUM INTO ?', [dest]);
    return dest;
  }

  static Future<List<Map<String, dynamic>>> historyDays() async {
    final db = await LocalDb.instance;
    final (lo, hi) = await DecodedStore.firstAndLastRecTs();
    if (lo != null && hi != null) await DayZoneStore.ensureRange(lo, hi);
    final rawRows = await db.rawQuery(
      DayClock.days.isNotEmpty
          ? 'SELECT z.date AS day_id, COUNT(*) AS raw_count, '
                'MIN(d.rec_ts) AS min_rec_ts, MAX(d.rec_ts) AS max_rec_ts '
                'FROM day_zone z JOIN decoded_onehz d ON d.rec_ts >= z.start_ts '
                'AND d.rec_ts < z.end_ts WHERE d.rec_ts > 0 AND ${derivableSourceSql('d.source')} '
                'GROUP BY z.date ORDER BY z.date DESC'
          : "SELECT strftime('%Y-%m-%d', rec_ts, 'unixepoch', 'localtime') AS day_id, "
                'COUNT(*) AS raw_count, MIN(rec_ts) AS min_rec_ts, MAX(rec_ts) AS max_rec_ts '
                'FROM decoded_onehz WHERE rec_ts > 0 AND ${derivableSourceSql()} '
                'GROUP BY day_id ORDER BY day_id DESC',
    );
    final derivedRows = await db.rawQuery(
      'SELECT r.day_id, r.algo_version, r.computed_at, r.finalized '
      'FROM day_result r '
      '${DayResultStore._servedDayJoin} '
      'ORDER BY r.day_id DESC',
    );
    final metricRows = await db.rawQuery(
      'SELECT date AS day_id, COUNT(*) AS metric_count '
      'FROM metric_series GROUP BY date',
    );
    final sessionRows = await db.rawQuery(
      "SELECT ${storedDayLabelSql('sessions.start_ts')} AS day_id, "
      'COUNT(*) AS session_count '
      'FROM sessions GROUP BY day_id',
    );
    final byDay = <String, Map<String, dynamic>>{};
    Map<String, dynamic> ensure(String dayId) => byDay.putIfAbsent(
      dayId,
      () => {
        'day_id': dayId,
        'raw_count': 0,
        'min_rec_ts': null,
        'max_rec_ts': null,
        'has_derived': false,
        'algo_version': null,
        'computed_at': null,
        'finalized': 0,
        'metric_count': 0,
        'session_count': 0,
      },
    );
    for (final row in rawRows) {
      final dayId = row['day_id']?.toString();
      if (dayId == null || dayId.isEmpty) continue;
      final m = ensure(dayId);
      m['raw_count'] = (row['raw_count'] as num?)?.toInt() ?? 0;
      m['min_rec_ts'] = (row['min_rec_ts'] as num?)?.toInt();
      m['max_rec_ts'] = (row['max_rec_ts'] as num?)?.toInt();
    }
    for (final row in derivedRows) {
      final dayId = row['day_id']?.toString();
      if (dayId == null || dayId.isEmpty) continue;
      final m = ensure(dayId);
      m['has_derived'] = true;
      m['algo_version'] = (row['algo_version'] as num?)?.toInt();
      m['computed_at'] = (row['computed_at'] as num?)?.toInt();
      m['finalized'] = (row['finalized'] as num?)?.toInt() ?? 0;
    }
    for (final row in metricRows) {
      final dayId = row['day_id']?.toString();
      if (dayId == null || dayId.isEmpty) continue;
      ensure(dayId)['metric_count'] =
          (row['metric_count'] as num?)?.toInt() ?? 0;
    }
    for (final row in sessionRows) {
      final dayId = row['day_id']?.toString();
      if (dayId == null || dayId.isEmpty) continue;
      ensure(dayId)['session_count'] =
          (row['session_count'] as num?)?.toInt() ?? 0;
    }
    final out = byDay.values.toList()
      ..sort(
        (a, b) => (b['day_id'] as String).compareTo(a['day_id'] as String),
      );
    return out;
  }

  /// The half-open LOCAL window `[startSec, endSec)` covering day [dayId].
  ///
  /// `endSec` is the NEXT local midnight, NOT `startSec + 86400`: a local
  /// calendar day is 23 h on spring-forward and 25 h on fall-back. With the
  /// flat +86400 this returned a window that overran into the next day's first
  /// hour (deleteDays silently deleted the following day's first hour of
  /// decoded_onehz / sessions / band_* / events) or fell an hour short
  /// (fall-back left the last hour behind, and the export dropped it). Shared
  /// with the UI/coach via day_label.dart so every layer agrees.
  static (int, int) _localDayWindow(String dayId) {
    final lo = localDayStartSec(dayId);
    final hi = localDayEndSec(dayId);
    if (lo == null || hi == null) {
      throw ArgumentError.value(dayId, 'dayId', 'not a YYYY-MM-DD day label');
    }
    return (lo, hi);
  }

  static Future<String> exportDays(Set<String> dayIds) async {
    final sorted = dayIds.toList()..sort();
    if (sorted.isEmpty) {
      throw ArgumentError('No days selected');
    }
    final src = await LocalDb.instance;
    final tmp = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final dest = p.join(tmp.path, 'openwoo_days_$stamp.db');
    await deleteDatabase(dest);
    final out = await openDatabase(
      dest,
      // `version:` is MANDATORY here. Without it sqflite throws
      // ArgumentError('onCreate must be null if no version is specified')
      // before opening anything — so this whole export path (Profile → Data
      // history → Export) had never once produced a file.
      version: LocalDb.schemaVersion,
      onCreate: (db, _) async {
        await LocalDb._createSamples(db);
        await LocalDb._createDecodedStore(db);
        await db.execute('CREATE INDEX idx_samples_ts ON samples(ts)');
        await LocalDb._createEvents(db);
        await LocalDb._createBandSignals(db);
        await LocalDb._createDerived(db);
        await LocalDb._createDayResult(db);
        await LocalDb._createUserTables(db);
        await LocalDb._createSyncState(db);
        await LocalDb._createSyncCursor(db);
        await LocalDb._createComputeState(db);
        await LocalDb._createPrimitiveArtifacts(db);
        await StepCoverageStore._create(db);
      },
    );

    try {
      // Every source read on the export path is PAGED on rowid. A day-ranged
      // `SELECT *` over `decoded_onehz` is 86,400 rows, and sqflite materialises
      // a whole result set as Java objects before any of it reaches Dart — the
      // same platform-heap exhaustion that OOMed the import path. Keyset, not
      // OFFSET, so paging stays linear.
      const exportPageSize = 2000;
      const rowidKey = '_rowid';

      /// Streams `table` (optionally filtered) into [out] one page at a time,
      /// calling [onPage] with each page after it has been written.
      ///
      /// [onPage] receives rows with the `$rowidKey` cursor column ALREADY
      /// stripped, so a callback can insert what it is handed without tripping
      /// over a column no destination table has. The cursor is read off the raw
      /// page here and never leaves this function.
      ///
      /// PAGING COLUMN: rowid, not the filtered column, so one helper serves
      /// every table regardless of what it is filtered on. That means a filtered
      /// page walks the rowid chain and tests the predicate per row rather than
      /// driving off the `rec_ts`/`ts` index. It stays cheap because both factors
      /// are small: `decoded_onehz` is bounded by `rawRetentionDays` (days, not
      /// years — it is pruned behind the data edge), and the never-pruned tables
      /// paged per day here are hundreds to thousands of rows. Measured on a real
      /// 435k-row ledger the worst case — the exhaustion page that scans to the
      /// end of the table — is ~10 ms. Revisit only if retention grows a lot;
      /// per-table cursors would need a composite `(ts, rowid)` key for the
      /// non-unique columns, which is not worth the complexity today.
      Future<void> copyPaged(
        String table, {
        String? where,
        List<Object?> whereArgs = const [],
        Future<void> Function(List<Map<String, Object?>> page)? onPage,
      }) async {
        var lastRowid = 0;
        while (true) {
          final clause = where == null ? '' : 'AND ($where) ';
          final page = await src.rawQuery(
            'SELECT rowid AS $rowidKey, * FROM $table '
            'WHERE rowid > ? $clause'
            'ORDER BY rowid ASC LIMIT ?',
            [lastRowid, ...whereArgs, exportPageSize],
          );
          if (page.isEmpty) return;
          final clean = [
            for (final row in page)
              <String, Object?>{
                for (final e in row.entries)
                  if (e.key != rowidKey) e.key: e.value,
              },
          ];
          await out.transaction((txn) async {
            final batch = txn.batch();
            for (final row in clean) {
              batch.insert(
                table,
                row,
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
            await batch.commit(noResult: true);
          });
          if (onPage != null) await onPage(clean);
          lastRowid = (page.last[rowidKey] as num).toInt();
          if (page.length < exportPageSize) return;
        }
      }

      Future<void> copyRows(
        String table, {
        String? where,
        List<Object?> whereArgs = const [],
      }) => copyPaged(table, where: where, whereArgs: whereArgs);

      Future<void> copyRawRange(int startSec, int endSec) async {
        // The day's 1 Hz rows stream page by page, and each page's RR beats are
        // pulled and written before the next page is read — so peak residency is
        // one page of `decoded_onehz` plus its beats, not a whole day of both.
        await copyPaged(
          'decoded_onehz',
          where: 'rec_ts >= ? AND rec_ts < ?',
          whereArgs: [startSec, endSec],
          onPage: (page) async {
            final recTsList = <Object?>[
              for (final row in page)
                if (row['rec_ts'] != null) row['rec_ts'],
            ];
            if (recTsList.isEmpty) return;
            // CHUNKED `IN (…)`: even one page's seconds can approach
            // SQLITE_MAX_VARIABLE_NUMBER, and a full day is 86,400 — two orders
            // of magnitude past it, so one giant statement could never bind.
            // Keyed on rec_ts (decoded_rr's key), which pulls exactly this page's
            // beats — a counter `IN` could over-match a reboot-reused counter.
            for (final chunk in LocalDb._sqlVarChunks(recTsList)) {
              final placeholders = List.filled(chunk.length, '?').join(',');
              final rr = await src.rawQuery(
                'SELECT * FROM decoded_rr WHERE rec_ts IN ($placeholders)',
                chunk,
              );
              if (rr.isEmpty) continue;
              await out.transaction((txn) async {
                final batch = txn.batch();
                for (final row in rr) {
                  batch.insert(
                    'decoded_rr',
                    Map<String, Object?>.from(row),
                    conflictAlgorithm: ConflictAlgorithm.replace,
                  );
                }
                await batch.commit(noResult: true);
              });
            }
          },
        );
        await copyRows(
          'samples',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        await copyRows(
          'events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        await copyRows(
          'band_events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        await copyRows(
          'band_battery',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        await copyRows(
          'sessions',
          where: 'start_ts >= ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
        await copyRows(
          'live_coverage',
          where: 'end_ts > ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
      }

      for (final dayId in sorted) {
        final (startSec, endSec) = _localDayWindow(dayId);
        await copyRawRange(startSec, endSec);
        await copyRows('day_result', where: 'day_id = ?', whereArgs: [dayId]);
        await copyRows('metric_series', where: 'date = ?', whereArgs: [dayId]);
        await copyRows(
          'metric_series_version',
          where: 'date = ?',
          whereArgs: [dayId],
        );
        await copyRows('journal', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('journal_metric', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('cycle_log', where: 'date = ?', whereArgs: [dayId]);
        for (final table in const [
          'body_weight_reading',
          'food_day_count',
          'day_zone',
        ]) {
          await copyRows(table, where: 'date = ?', whereArgs: [dayId]);
        }
        final (zoneStart, zoneEnd) = _localDayWindow(dayId);
        await copyRows(
          'zone_change',
          where:
              'at_ts = (SELECT MAX(at_ts) FROM zone_change WHERE at_ts <= ?) '
              'OR (at_ts > ? AND at_ts < ?)',
          whereArgs: [zoneStart, zoneStart, zoneEnd],
        );
        await copyRows('notifications', where: 'date = ?', whereArgs: [dayId]);
        await copyRows(
          'sleep_session_candidates',
          where: 'day_id = ?',
          whereArgs: [dayId],
        );
        await copyRows(
          'wake_day_features',
          where: 'day_id = ?',
          whereArgs: [dayId],
        );
      }
      // Custom journal field definitions are not day-scoped, so they ride along
      // whole. Without them an exported day carries numbers under keys like
      // `custom_magnesium` with no label, no unit and no idea what scale they
      // are on — the values survive the export and their meaning does not.
      await copyRows('journal_field_def');
      return dest;
    } finally {
      await out.close();
    }
  }

  static Future<int> deleteDays(Set<String> dayIds) async {
    final sorted = dayIds.toList()..sort();
    if (sorted.isEmpty) return 0;
    final db = await LocalDb.instance;
    int deleted = 0;
    Future<void> deleteByIn(
      Transaction txn,
      String table,
      String column,
      List<String> values,
    ) async {
      // Chunked: "select all" on a multi-year history binds one day label per
      // parameter, which would blow SQLITE_MAX_VARIABLE_NUMBER.
      for (final chunk in LocalDb._sqlVarChunks(values)) {
        final placeholders = List.filled(chunk.length, '?').join(',');
        deleted += await txn.rawDelete(
          'DELETE FROM $table WHERE $column IN ($placeholders)',
          chunk,
        );
      }
    }

    await db.transaction((txn) async {
      for (final dayId in sorted) {
        final (startSec, endSec) = _localDayWindow(dayId);
        deleted += await txn.delete(
          'decoded_rr',
          where: 'rec_ts >= ? AND rec_ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'decoded_onehz',
          where: 'rec_ts >= ? AND rec_ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'samples',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'band_events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'band_battery',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        // CASCADE the GPS route and the typed sets BEFORE their session row
        // disappears — otherwise the join key is gone and every lat/lng point
        // of a deleted run (and every logged set) stays on disk forever. Must
        // run first: once `sessions` is deleted the subquery is empty and the
        // children are unreachable.
        for (final child in const [
          'workout_route',
          'workout_split',
          'session_detail',
          'strength_set',
        ]) {
          deleted += await txn.rawDelete(
            'DELETE FROM $child WHERE session_id IN '
            '(SELECT id FROM sessions WHERE start_ts >= ? AND start_ts < ?)',
            [startSec, endSec],
          );
        }
        deleted += await txn.delete(
          'sessions',
          where: 'start_ts >= ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'live_coverage',
          where: 'end_ts > ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
      }
      await deleteByIn(txn, 'day_result', 'day_id', sorted);
      await deleteByIn(txn, 'metric_series', 'date', sorted);
      await deleteByIn(txn, 'metric_series_version', 'date', sorted);
      await deleteByIn(txn, 'journal', 'date', sorted);
      await deleteByIn(txn, 'journal_metric', 'date', sorted);
      await deleteByIn(txn, 'cycle_log', 'date', sorted);
      await deleteByIn(txn, 'notifications', 'date', sorted);
      await deleteByIn(txn, 'sleep_session_candidates', 'day_id', sorted);
      await deleteByIn(txn, 'wake_day_features', 'day_id', sorted);
      // Day-keyed USER rows. Same class of leak as workout_route: "delete this
      // day" must not leave the user's own logged health data behind.
      await deleteByIn(txn, 'cycle_symptom', 'date', sorted);
      await deleteByIn(txn, 'workout_suggestions', 'date', sorted);
      await deleteByIn(txn, 'sleep_override', 'day_id', sorted);
      await deleteByIn(txn, 'sleep_nap', 'day_id', sorted);
      for (final date in sorted) {
        for (final prefix in [
          'nap_proposals:',
          'nap_dirty:',
          'nap_corrected:',
        ]) {
          await txn.delete(
            'baselines',
            where: 'key = ?',
            whereArgs: ['$prefix$date'],
          );
        }
      }
    });
    return deleted;
  }
}
