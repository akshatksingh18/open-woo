part of 'db.dart';

/// The decoded 1 Hz / RR substrate's public writes and reads: record ingest,
/// recorded-second counts, the latest sample and the derive-window reads, split
/// out of [LocalDb] by concern. The decode-and-queue path the schema ladder
/// replays through stays in [LocalDb].
abstract final class DecodedStore {
  /// Recorded 1 Hz seconds in [startSec, endSec), or null when that span is
  /// older than the retained decoded window.
  static Future<int?> recordedSecondsBetween(int startSec, int endSec) async {
    final db = await LocalDb.instance;
    final oldest = Sqflite.firstIntValue(
      await db.rawQuery('SELECT MIN(ts_ms) FROM decoded_onehz'),
    );
    if (oldest == null || oldest > startSec * 1000) return null;
    return Sqflite.firstIntValue(
      await db.rawQuery(
        'SELECT COUNT(*) FROM decoded_onehz WHERE ts_ms >= ? AND ts_ms < ?',
        [startSec * 1000, endSec * 1000],
      ),
    );
  }

  /// Resolve the rec_ts (epoch sec) to store: reuse the already-decoded value from
  /// [raw] (ble_engine sets it from the record it parsed) to avoid a double-decode,
  /// else decode the hex here, else fall back to captured_at/1000.
  static int _recTsFor(RawRecord raw) {
    if (raw.recTs != null && raw.recTs! > 0) return raw.recTs!;
    return LocalDb.decodeRecTs(raw.hex, fallbackSec: raw.capturedAt ~/ 1000);
  }

  /// Store a raw record (+ optional decoded sample). Idempotent on frame hex.
  /// Raw is written FIRST (raw-first invariant). Returns true if newly inserted.
  /// LIVE packets pass sample=null — the backend field-decodes them from raw.
  static Future<bool> insert(RawRecord raw, Sample? sample) async {
    final db = await LocalDb.instance;
    var inserted = false;
    await db.transaction((txn) async {
      final batch = txn.batch();
      LocalDb._queueDecodedOneHz(batch, raw, sample);
      await batch.commit(noResult: true);
      inserted = true;
    });
    return inserted;
  }

  /// Insert many records in ONE transaction. During a historical drain this is
  /// far faster than a transaction-per-record (one fsync instead of thousands).
  /// `samples` is now purely an ingest carrier for decoded fields; rows are
  /// persisted into decoded_onehz/decoded_rr, not into the legacy `samples`
  /// table. Raw-first is preserved — callers flush this before ACKing a sync batch.
  static Future<void> insertBatch(
    List<RawRecord> raws,
    List<Sample?> samples,
  ) async {
    if (raws.isEmpty) return;
    final db = await LocalDb.instance;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (var i = 0; i < raws.length; i++) {
        final raw = raws[i];
        final sample = samples[i];
        LocalDb._queueDecodedOneHz(batch, raw, sample);
      }
      await batch.commit(noResult: true);
    });
  }

  /// Columns [Sample.fromDecodedRow] reads. Deliberately NOT `*`: the accel /
  /// spo2 / raw-skin-temp columns are bulk and latestSample does not use
  /// them (the derive path has its own wider query).
  static const List<String> _sampleColumns = [
    'counter',
    'rec_ts',
    'hr',
    'step_count',
    'step_cadence',
    'activity_class',
    'skin_temp_c',
    'on_wrist',
    'hr_valid',
    'hr_alt',
  ];

  /// [kPrimaryBandSourceSql]:the app keeps this as `lastSynced`,whose
  /// `tsEpoch` is the fallback frontier behind the `rec_ts_hw` cursor — how
  /// fresh the BAND is. A peripheral sensor's second must not make a band
  /// that has not synced in two days read as current.
  static Future<Sample?> latestSample() async {
    final db = await LocalDb.instance;
    final decodedRows = await db.query(
      'decoded_onehz',
      columns: _sampleColumns,
      where: kPrimaryBandSourceSql,
      orderBy: 'rec_ts DESC, counter DESC',
      limit: 1,
    );
    if (decodedRows.isNotEmpty) {
      return Sample.fromDecodedRow(decodedRows.first);
    }
    final rows = await db.query('samples', orderBy: 'ts DESC', limit: 1);
    return rows.isEmpty ? null : Sample.fromDbMap(rows.first);
  }

  /// `(firstRecTs, lastRecTs)` in unix seconds over canonical decoded 1 Hz rows,
  /// or `(null, null)` when nothing has been decoded yet.
  ///
  /// Its ONE production caller is [recTsMaxByDay], which uses it purely
  /// as the span to walk — so this is an ADMISSION read ([derivableSourceSql]),
  /// not a band-edge one. Band-only here would clip a verified second source's
  /// days out of derivation entirely, before any of them reached the day walk.
  /// (The old doc comment claimed the onboarding progress bar; that call site
  /// is gone.)
  static Future<(int?, int?)> firstAndLastRecTs() async {
    final db = await LocalDb.instance;
    final rows = await db.rawQuery(
      // rec_ts > 0, matching DiagnosticsStore.rawStats()/lastRecTs() —
      // a stray rec_ts=0 row (e.g. via _queueDecodedOneHz's `raw.recTs ??
      // decoded.tsEpoch`, which only substitutes on null, not on an explicit 0)
      // would otherwise make MIN(rec_ts) return 0 and render "Data from Jan 1"
      // (1970 epoch).
      'SELECT MIN(rec_ts) AS lo, MAX(rec_ts) AS hi FROM decoded_onehz '
      'WHERE rec_ts > 0 AND ${derivableSourceSql()}',
    );
    if (rows.isEmpty) return (null, null);
    final lo = (rows.first['lo'] as num?)?.toInt();
    final hi = (rows.first['hi'] as num?)?.toInt();
    return (lo, hi);
  }

  /// `{localDayLabel -> MAX(rec_ts)}` over canonical decoded 1 Hz rows, grouped
  /// by the LOCAL calendar day of the record's real time.
  ///
  /// One bounded `MAX(rec_ts)` per local day in the retained span, NOT one
  /// `GROUP BY strftime(…, 'localtime')` over the whole table. That grouping key
  /// is a function of the column, so SQLite could use no index for it: it was a
  /// full scan of every retained second plus a temp b-tree — 91 ms on a 3-day
  /// (259 k row) table on desktop, and the derive calls this up to three times
  /// a pass. `rec_ts` is the INTEGER PRIMARY KEY (the rowid), so a bounded
  /// `MAX(rec_ts) WHERE rec_ts >= a AND rec_ts < b` is a single index seek, and
  /// the span is bounded by `rawRetentionDays` in any healthy install.
  ///
  /// The day walk goes through [localDayEndSec] rather than `+ 86400` for the
  /// reason that helper documents: a local calendar day is 23 h on a
  /// spring-forward and 25 h on a fall-back, and the old `strftime('localtime')`
  /// grouping got that right, so the replacement has to as well.
  static Future<Map<String, int>> recTsMaxByDay() async {
    final (lo, hi) = await firstAndLastRecTs();
    if (lo == null || hi == null) return {};
    await DayZoneStore.ensureRange(lo, hi);
    final db = await LocalDb.instance;
    final out = <String, int>{};
    var day = dayLabelAtSec(lo);
    // Bounded by the number of days actually present. `localDayEndSec` returns
    // null only for a malformed label, which `dayLabelOf` cannot produce — the
    // guard is there so a future change can never spin here.
    for (var guard = 0; guard < 4000; guard++) {
      final end = localDayEndSec(day);
      if (end == null) break;
      final rows = await db.rawQuery(
        'SELECT MAX(rec_ts) AS mx FROM decoded_onehz '
        'WHERE rec_ts > 0 AND ${derivableSourceSql()} '
        'AND rec_ts >= ? AND rec_ts < ?',
        [localDayStartSec(day) ?? 0, end],
      );
      final mx = rows.isEmpty ? null : (rows.first['mx'] as num?)?.toInt();
      if (mx != null) out[day] = mx;
      if (end > hi) break;
      day = dayLabelAtSec(end);
    }
    return out;
  }

  /// Decoded 1 Hz frames in record-time order. This is the preferred derive
  /// read path: smaller than raw hex, directly queryable, and already split into
  /// canonical columns.
  static Future<List<Map<String, dynamic>>> oneHzByRecTsRange({
    required int limit,
    required int fromRecTs,
    required int toRecTs,
    int? afterRecTs,
    int? afterCounter,
  }) async {
    final db = await LocalDb.instance;
    if (afterRecTs == null || afterCounter == null) {
      return db.rawQuery(
        'SELECT counter, rec_ts, hr, ax, ay, az, '
        'spo2_red_raw, spo2_ir_raw, skin_temp_raw, '
        'step_count, step_cadence, activity_class, skin_temp_c, '
        'on_wrist, hr_valid, hr_alt, device_family '
        'FROM decoded_onehz '
        'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
        'ORDER BY rec_ts ASC, counter ASC LIMIT ?',
        [fromRecTs, toRecTs, limit],
      );
    }
    return db.rawQuery(
      'SELECT counter, rec_ts, hr, ax, ay, az, '
      'spo2_red_raw, spo2_ir_raw, skin_temp_raw, '
      'step_count, step_cadence, activity_class, skin_temp_c, '
      'on_wrist, hr_valid, hr_alt, device_family '
      'FROM decoded_onehz '
      'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
      'AND (rec_ts > ? OR (rec_ts = ? AND counter > ?)) '
      'ORDER BY rec_ts ASC, counter ASC LIMIT ?',
      [fromRecTs, toRecTs, afterRecTs, afterRecTs, afterCounter, limit],
    );
  }

  /// Sparse RR beats for one contiguous decoded 1 Hz page, by its rec_ts window.
  ///
  /// [fromRecTs] / [toRecTs] are the page's first and last record seconds (the
  /// page is ordered `rec_ts ASC`, so first = min, last = max). decoded_rr shares
  /// the rec_ts key with decoded_onehz, so `[fromRecTs, toRecTs]` on the PK
  /// contains exactly the page's beats — bounded, indexed, and immune to the
  /// strap's reboot counter reset (the old counter-span read could degenerate to
  /// `counter >= high AND counter <= low` = zero rows, silently dropping a whole
  /// page's RR).
  static Future<List<Map<String, dynamic>>> rrByRecTsRange({
    required int fromRecTs,
    required int toRecTs,
  }) async {
    final db = await LocalDb.instance;
    final lo = fromRecTs <= toRecTs ? fromRecTs : toRecTs;
    final hi = fromRecTs <= toRecTs ? toRecTs : fromRecTs;
    return db.rawQuery(
      // `beat_ts_ms` is the MEASURED beat instant (`beatTimesMs`); `rr_ts_ms` is
      // `rec_ts * 1000`, a whole-second staircase that says every beat inside
      // one record happened at the same millisecond. Both are returned because
      // `beat_ts_ms` is NULL on every row banked before the column existed and
      // on every source that carries no sub-second — the reader coalesces.
      'SELECT rec_ts, beat_index, rr_ts_ms, rr_ms, beat_ts_ms FROM decoded_rr '
      'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
      'ORDER BY rec_ts ASC, beat_index ASC',
      [lo, hi],
    );
  }

  /// The DATA EDGE — the timestamp (epoch seconds) of the last canonical 1 Hz
  /// record we've durably stored.
  static Future<int?> lastRecTs() async {
    final db = await LocalDb.instance;
    return Sqflite.firstIntValue(
      await db.rawQuery(
        // [kPrimaryBandSourceSql], NOT [derivableSourceSql]: the data edge is
        // the BAND's edge. A peripheral sensor's second is not evidence the
        // strap synced, and letting it move this would tell the sync engine it
        // made progress it did not make.
        //
        // Note: the derive engine reads this as "now, in data time" (its
        // finalization anchor, and `dataNowSec <= 0` short-circuits the whole
        // pass), which is a DIFFERENT question — an install with a verified
        // strap and no band would derive nothing. The upgrade is a sibling
        // `lastAdmittedRecTs()` on [derivableSourceSql] for the derive callers,
        // added when a second admitted source actually exists; splitting it now
        // would be two names for one query.
        'SELECT MAX(rec_ts) FROM decoded_onehz '
        'WHERE rec_ts > 0 AND $kPrimaryBandSourceSql',
      ),
    );
  }
}
