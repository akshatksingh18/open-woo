part of 'db.dart';

/// The band's event stream: the `events` / `band_events` write (with the
/// battery row an event carries) and the windowed read, split out of [LocalDb]
/// by concern.
abstract final class BandEventStore {
  static Future<void> insert(int eventId, int ts, String hex) async {
    final capturedAt = DateTime.now().millisecondsSinceEpoch;
    // Parse BEFORE acquiring the handle so both inserts run back-to-back on one
    // validated `db` with no intervening await — minimizing the closed-DB race
    // window. Best-effort: a background teardown that closes the DB mid-write
    // must not crash the app (the band re-sends events).
    final parsed = () {
      try {
        return proto.parseEvent(proto.hexToBytes(hex));
      } catch (_) {
        return null;
      }
    }();
    final battery = parsed == null
        ? null
        : BandBatteryStore.rowFromEvent(parsed);
    await LocalDb._guardedWrite((db) async {
      await db.insert('events', {
        'hex': hex,
        'event_id': eventId,
        'ts': ts,
        'captured_at': capturedAt,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await db.insert('band_events', {
        'hex': hex,
        'event_id': eventId,
        'name': parsed?.name ?? proto.EventId.name(eventId),
        'ts': parsed?.tsEpoch ?? ts,
        'payload_json': jsonEncode(
          parsed?.decoded ?? const <String, dynamic>{},
        ),
        'captured_at': capturedAt,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      if (battery != null) {
        await db.insert(
          'band_battery',
          battery,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    }, bestEffort: true);
  }

  /// Events whose `ts` (epoch SECONDS) is in the half-open window
  /// `[fromTs, toTs)`, oldest first. Bounded BY THE WINDOW, not by an unrelated
  /// global page, so a day's markers can never be crowded out by older rows.
  /// [limit] is a defensive cap on a pathological window only.
  static Future<List<Map<String, dynamic>>> inRange(
    int fromTs,
    int toTs, {
    int limit = 5000,
  }) async {
    final db = await LocalDb.instance;
    return db.query(
      'events',
      where: 'ts >= ? AND ts < ?',
      whereArgs: [fromTs, toTs],
      orderBy: 'ts ASC',
      limit: limit,
    );
  }
}
