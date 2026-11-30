part of 'db.dart';

/// The durable archive of undecodable band records: the write, the re-drive
/// through today's decoders and the thinning, split out of [LocalDb] by concern.
abstract final class RawArchiveStore {
  /// Persist an undecodable historical record to the durable archive (never
  /// pruned). Used by the immediate fallback path; the drain path archives inside
  /// the same commit transaction as the batch (see [SyncLedgerStore.commitBatch]).
  static Future<void> archive(ArchiveRecord a) async {
    final db = await LocalDb.instance;
    await db.insert('raw_archive', {
      'counter': a.counter,
      'hex': a.hex,
      'packet_type': a.packetType,
      'rec_ts': a.recTs,
      'captured_at': a.capturedAt,
      'reason': a.reason,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// The `raw_archive.reason` values [redrive] will retry.
  ///
  /// A reason names the RECORD VERSION a build could not decode, and only the
  /// per-second records map onto 1 Hz rows at all: gen5's v20/v21/v26 and
  /// gen4's v25 are deep buffers this build IDENTIFIES correctly and
  /// deliberately does not store as seconds (see `_ingestHistoricalFrame`), so
  /// retrying them re-reads half a gigabyte of hex to re-learn the same answer.
  /// MEASURED on the real MG export: `undecodable_rec_v20` alone is 115,672
  /// rows and 492 MB. A future format that becomes re-drivable gets a line
  /// here, by name.
  static const List<String> redrivableReasons = [
    // gen5's per-second summary. 1,035 of these sit in the MG export, archived
    // before this month's decoder fixes under a gravity window that was gen4's
    // — 0.5-1.8 g on a NORMALISED vector, applied to gen5's raw per-axis means.
    // All 1,035 decode today, gravity included.
    'undecodable_rec_v18',
    // The same records under a reason string an older build wrote and nothing
    // writes any more. Both labels are stale, which is the whole point.
    'partial_decode_v18_no_gravity',
    // gen4's R24, for symmetry — a record the R24 chain rejected once may
    // decode under a later firmware fallback. Zero rows carry it on any of the
    // three real exports; it costs nothing to include and is the case this
    // would otherwise have to be rewritten for.
    'undecodable_rec_v24',
  ];

  /// GATES 4b — replay the archive through the CURRENT decoders, into
  /// `decoded_onehz` / `decoded_rr`. Returns the seconds recovered.
  ///
  /// `raw_archive` holds frames a BUILD could not turn into a [Sample]. That is
  /// a statement about the build, not about the bytes — and nothing ever went
  /// back to re-read them, so the archive silently became a graveyard rather
  /// than the recovery store it was created to be. On the real MG export that
  /// is 1,035 seconds of gen5 history the app already owns, carrying HR, R-R,
  /// steps, sleep state and a skin temperature populated on 1,035 of 1,035.
  ///
  /// Run ONCE, from the migration ladder: off the ACK-critical sync path, and
  /// never on the launch path of a DB that has already had it.
  ///
  /// THREE THINGS IT DOES NOT DO:
  ///
  ///  * It does not touch a second `decoded_onehz` already holds.
  ///    [_queueDecodedOneHz] writes REPLACE (newest-wins, for a re-offload of a
  ///    live second) and a replay is the opposite case: a frame that FAILED to
  ///    decode must never evict one that succeeded. Collisions are skipped.
  ///  * It does not stamp `device_family`. A replay has no live link to ask,
  ///    and the record version does not answer it either — v18 exists on BOTH
  ///    generations (gen4 lists v7/v9/v18 as unconfirmed field maps). NULL is
  ///    the documented value for exactly this case, and the metrics that need
  ///    the family will correctly refuse rather than assume gen4.
  ///  * It does not delete, thin or relabel the archived row. The bytes stay
  ///    exactly where they are, under the reason they were captured with.
  static Future<int> redrive(Database db) async {
    // Both are cheap and both are required: a DB whose ladder has not created
    // the archive yet (or is mid-ladder) must no-op rather than throw — a throw
    // in here rolls the WHOLE upgrade back and quarantines the database.
    for (final t in const ['raw_archive', 'decoded_onehz']) {
      final present = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [t],
      );
      if (present.isEmpty) return 0;
    }
    // SELF-DETECTING, because this runs from BOTH sides of the v47 rung: from
    // the oldV<44 ladder step, where `decoded_onehz` is still keyed by rec_ts
    // alone and naming `device_id` would throw inside onUpgrade (quarantining
    // the database), and from the app/tests on a re-keyed table. One PRAGMA.
    final preDeviceKey = !(await LocalDb._columnsOf(
      db,
      'decoded_onehz',
    )).contains('device_id');

    final marks = List.filled(redrivableReasons.length, '?').join(',');
    // Paged on `hex`, which is the table's PRIMARY KEY — a stable, total order
    // that needs no extra index and no offset scan.
    var afterHex = '';
    var recovered = 0;
    while (true) {
      final rows = await db.rawQuery(
        'SELECT hex, counter, packet_type, rec_ts, captured_at '
        'FROM raw_archive WHERE reason IN ($marks) AND hex > ? '
        'ORDER BY hex ASC LIMIT 500',
        [...redrivableReasons, afterHex],
      );
      if (rows.isEmpty) return recovered;
      afterHex = rows.last['hex'] as String;

      // Decode first, keyed by the second each record claims. Two archived
      // frames for the same second collapse here rather than fighting over the
      // primary key inside the batch.
      final byRecTs = <int, (RawRecord, Sample)>{};
      for (final r in rows) {
        final raw = RawRecord(
          counter: (r['counter'] as num?)?.toInt() ?? 0,
          packetType: (r['packet_type'] as num?)?.toInt() ?? 0,
          hex: r['hex'] as String,
          capturedAt: (r['captured_at'] as num?)?.toInt() ?? 0,
          recTs: (r['rec_ts'] as num?)?.toInt(),
        );
        final s = LocalDb._decodeOneHzSample(raw);
        // Still undecodable under today's decoders. Left in the archive,
        // untouched, for the build that can read it.
        if (s == null) continue;
        final recTs = LocalDb._recTsFrom(raw, s);
        // `rec_ts` is NULL on every archived row on all three real exports (we
        // archive a frame precisely because we never learned its time), so this
        // is the decoded timestamp — and a record with no plausible time has
        // nowhere to land in a table keyed by one.
        if (recTs <= 0) continue;
        byRecTs[recTs] = (raw, s);
      }
      if (byRecTs.isEmpty) continue;

      final keys = byRecTs.keys.toList();
      final taken = <int>{};
      for (var i = 0; i < keys.length; i += 400) {
        final end = i + 400 < keys.length ? i + 400 : keys.length;
        final slice = keys.sublist(i, end);
        for (final e in await db.rawQuery(
          'SELECT rec_ts FROM decoded_onehz WHERE rec_ts IN '
          '(${List.filled(slice.length, '?').join(',')})',
          slice,
        )) {
          taken.add((e['rec_ts'] as num).toInt());
        }
      }

      final batch = db.batch();
      var queued = 0;
      for (final e in byRecTs.entries) {
        if (taken.contains(e.key)) continue;
        final (raw, sample) = e.value;
        // `sample` is handed back as `preferred` so the hex is decoded once,
        // not twice; `_queueDecodedOneHz` returns it straight back out.
        // `deviceFamily` is deliberately omitted — see the doc comment.
        if (LocalDb._queueDecodedOneHz(
              batch,
              raw,
              sample,
              preDeviceKey: preDeviceKey,
            ) >
            0) {
          queued++;
          recovered++;
        }
      }
      if (queued > 0) await batch.commit(noResult: true);
    }
  }

  /// One in this many `undecodable_rec_v20` frames is kept behind the retention
  /// edge. A STATED RATE, not a byte budget, so what survives is auditable: a
  /// future decode gets 1 record a minute of whatever the band was banking,
  /// which is a sample, not a recording.
  ///
  /// Sampled on `counter`, which resets to ~0 on a band reboot — that makes the
  /// sample slightly uneven across reboots and does not matter at all; what it
  /// buys is a rule you can re-run and get the same rows back.
  static const int keepEvery = 60;

  /// The one `reason` this thinning applies to, and the reason it exists.
  ///
  /// MEASURED on the real MG export: `undecodable_rec_v20` is 115,672 rows of
  /// 4,256-char hex = 492 MB of the 538 MB `raw_archive` holds, banked in 11
  /// days. That is ~45 MB/day, ~16 GB/year, and `auto_backup.dart` gzips the
  /// whole database on a schedule. Nothing else in the table is close: v26 is
  /// 25,804 rows for 3.9 MB and gen4's v25 is 28,395 rows for 4.3 MB — both
  /// 152-char frames, and v25 is a channel we have since identified, so
  /// thinning either would cost real evidence and save nothing. One `reason`,
  /// one WHERE clause. A future format that turns out to be this big gets its
  /// own line here, by name — the diagnostics already break the table down by
  /// reason, so it shows up before it hurts.
  static const String _thinnedReason = 'undecodable_rec_v20';

  /// Thin the undecodable archive: drop all but 1-in-[keepEvery]
  /// `undecodable_rec_v20` frames captured before [beforeMs]. Returns the rows
  /// deleted.
  ///
  /// Gated on `captured_at` and NOT `rec_ts`: `rec_ts` is NULL for every row in
  /// this table on all three real exports (142,511 of 142,511), which is not an
  /// accident — we archive a frame precisely BECAUSE we could not decode it, so
  /// we never learned its record time. When we received it is the only time we
  /// have.
  ///
  /// Called only from [StorageRetentionStore.pruneDecodedBefore], so full-rate
  /// frames live exactly as long as the 1 Hz substrate they arrived with, and
  /// the sample lives forever.
  static Future<int> thinBefore(int beforeMs) async {
    final db = await LocalDb.instance;
    return db.transaction((txn) => _thinVia(txn, beforeMs));
  }

  static Future<int> _thinVia(DatabaseExecutor txn, int beforeMs) async {
    return txn.delete(
      'raw_archive',
      // `counter` is NOT NULL in practice but the column is nullable, and
      // `NULL % 60` is NULL — so a counter-less row would never match and would
      // be kept. Keeping an unsampleable frame is the safe direction.
      where: 'reason = ? AND captured_at < ? AND counter % ? != 0',
      whereArgs: [_thinnedReason, beforeMs, keepEvery],
    );
  }
}
