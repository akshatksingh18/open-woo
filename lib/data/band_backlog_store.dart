part of 'db.dart';

/// The band's per-connect `pages_behind` backlog readings, logged and read back
/// for the storage-headroom work, split out of [LocalDb] by concern.
abstract final class BandBacklogStore {
  /// Record one connect's `pages_behind` reading. [ts] is epoch SECONDS.
  ///
  /// LOGGING ONLY for now, by instruction: no copy, no notification, no
  /// headroom estimate. `free_records / records-per-day` is the headroom in
  /// days and `wrap_count` moving means a loss already happened, but the
  /// records-per-day divisor is per-device and has to be established from real
  /// logged data before any number goes in front of a user. This is what
  /// establishes it.
  static Future<void> put({
    required int ts,
    int? written,
    int? used,
    int? capacity,
    int? trimPage,
    int? wrapCount,
    int? freeRecords,
    String? deviceFamily,
  }) async {
    final db = await LocalDb.instance;
    await db.insert('band_backlog', {
      'ts': ts,
      'written': written,
      'used': used,
      'capacity': capacity,
      'trim_page': trimPage,
      'wrap_count': wrapCount,
      'free_records': freeRecords,
      // Unknown provenance stays NULL — never defaulted to gen4.
      'device_family': deviceFamily,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The most recent [limit] backlog readings, newest first.
  static Future<List<Map<String, dynamic>>> recent({int limit = 60}) async {
    final db = await LocalDb.instance;
    return db.query('band_backlog', orderBy: 'ts DESC', limit: limit);
  }
}
