// Import, privacy and persistence regressions. Synthetic inputs only.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:open_woo/data/db.dart';
import 'package:open_woo/data/body_log.dart';
import 'package:open_woo/data/day_label.dart';
import 'package:open_woo/data/nutrition_store.dart';
import 'package:open_woo/data/local_repository_impl.dart';
import 'package:open_woo/gps/run_history.dart';
import 'package:open_woo/gps/route_models.dart';
import 'package:open_woo/gps/workout_clock.dart';
import 'package:open_woo/compute/profile.dart';
import 'package:open_woo/state/app_state.dart';
import 'package:open_woo/state/prefs.dart';
import '../support/root_path_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  final start = DateTime.utc(2026, 9, 1, 8);

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = Directory(
      'build/research-local/build98-boundary-files',
    ).absolute;
    await root.create(recursive: true);
    PathProviderPlatform.instance = RootPathProvider(root.path);
    LocalDb.dbName = p.join(root.path, 'synthetic.sqlite');
    await LocalDb.close();
    await databaseFactory.deleteDatabase(LocalDb.dbName);
    db = await LocalDb.instance;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    await LocalDb.wipeAll();
    DayClock.install([], []);
  });
  tearDown(() async {
    for (final row in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'synthetic_%'",
    )) {
      final name = row['name'] as String;
      await db.execute('DROP TRIGGER "${name.replaceAll('"', '""')}"');
    }
    DayClock.install([], []);
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(LocalDb.dbName);
  });

  test('CONTROL: day copy is atomic when its second food write fails', () async {
    FoodEntry entry(String id, String label) => FoodEntry(
      id: id,
      date: '2026-09-01',
      atTs: start.millisecondsSinceEpoch ~/ 1000,
      meal: 'breakfast',
      label: label,
      kcal: 100,
    );
    await db.execute(
      "CREATE TRIGGER synthetic_food_fail BEFORE INSERT ON food_entry WHEN NEW.label='Second' BEGIN SELECT RAISE(ABORT,'synthetic second-food refusal'); END",
    );
    await expectLater(
      NutritionDb.logDayCopy(
        db,
        date: '2026-09-02',
        reviewed: [entry('first', 'First'), entry('second', 'Second')],
      ),
      throwsA(anything),
    );
    expect(await NutritionDb.entriesForDay(db, '2026-09-02'), isEmpty);
  });
  test(
    'CONTROL: removing first weight reading promotes the next reading',
    () async {
      await BodyLogDb.putWeight(
        '2026-09-01',
        70,
        'kg',
        at: start,
        historyOnly: true,
      );
      await BodyLogDb.putWeight(
        '2026-09-01',
        71,
        'kg',
        at: start.add(const Duration(hours: 1)),
        historyOnly: true,
      );
      final readings = await BodyLogDb.readingsOn('2026-09-01');
      await BodyLogDb.deleteReading(readings.first.id);
      expect((await BodyLogDb.weightOn('2026-09-01'))!.kg, 71);
    },
  );
  test(
    'regression: private run stays out of aggregate inputs and contributes real maintenance movement',
    () async {
      const id = 'synthetic-private-run';
      final now = DateTime.now().subtract(const Duration(hours: 2));
      final begin = now.millisecondsSinceEpoch ~/ 1000;
      await SessionStore.put({
        'id': id,
        'start_ts': begin,
        'end_ts': begin + 1200,
        'status': 'done',
        'type': 'running',
        'private': 1,
        'created_at': begin,
      });
      final points = [
        for (var i = 0; i <= 120; i++)
          RoutePoint(
            seq: i,
            tsMs: (begin + i * 10) * 1000,
            lat: 1 + i * 0.00027,
            lng: 2,
          ),
      ];
      await WorkoutRouteStore.appendPoints(id, [
        for (final point in points) point.toRow(id),
      ]);
      final repo = LocalRepositoryImpl(getProfileMap: () => null);
      final history = await repo.getWorkouts(range: 'all');
      expect((history['summary'] as Map)['count'], 0);
      runsChanged();
      final runs = await loadRuns(repo, includePrivate: false);
      expect(runs, isEmpty);
      // Privacy hides aggregate results, not real movement from maintenance.
      expect((await loadRuns(repo)).single.meters, greaterThan(0));
      runsChanged();
    },
  );
  test(
    'regression: partial database import publishes committed rows and can resume',
    () async {
      final entry = FoodEntry(
        id: 'synthetic-merge-food',
        date: '2026-09-01',
        meal: 'breakfast',
        label: 'Synthetic merge food',
        kcal: 100,
      );
      await NutritionDb.put(db, entry);
      await BodyLogDb.putWeight(
        '2026-09-01',
        70,
        'kg',
        at: start,
        historyOnly: true,
      );
      final snapshot = await DataExportStore.copy();
      final app = AppState.forTesting()
        ..repo = LocalRepositoryImpl(getProfileMap: () => null);
      try {
        await LocalDb.wipeAll();
        final before = app.insightsRevision.value,
            foodBefore = NutritionDb.revision.value;
        await db.execute(
          "CREATE TRIGGER synthetic_restore_fail BEFORE INSERT ON body_weight_reading BEGIN SELECT RAISE(ABORT,'synthetic later-table refusal'); END",
        );
        await expectLater(app.importEdgeBackup(snapshot), throwsA(anything));
        expect((await NutritionDb.entriesForDay(db, '2026-09-01')).length, 1);
        expect(await BodyLogDb.readingsOn('2026-09-01'), isEmpty);
        expect(app.insightsRevision.value, greaterThan(before));
        expect(NutritionDb.revision.value, greaterThan(foodBefore));
        expect(app.lastImportRecords, greaterThan(0));
        expect(await BodyLogDb.weights(), isEmpty);
        await db.execute('DROP TRIGGER synthetic_restore_fail');
        await app.importEdgeBackup(snapshot);
        expect((await BodyLogDb.weightOn('2026-09-01'))!.kg, 70);
      } finally {
        app.dispose();
        await File(snapshot).delete();
      }
    },
  );
  test(
    'regression: failed pause shows an error and retry restores the original pause instant',
    () async {
      const id = 'synthetic-pause-failure';
      final c = WorkoutClock(id, start, profile: const Profile(weightKg: 70));
      WorkoutClock.current = c;
      try {
        await c.persist();
        await db.execute(
          "CREATE TRIGGER synthetic_pause_fail BEFORE INSERT ON baselines WHEN NEW.key='calculation:workout.clock.$id' BEGIN SELECT RAISE(ABORT,'synthetic pause save refusal'); END",
        );
        c.setPaused(true, start.add(const Duration(minutes: 5)));
        try {
          await WorkoutClock.flushWrites();
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(c.pausedAt, isNotNull);
        expect(WorkoutClock.saveError.value, isNotNull);
        await db.execute('DROP TRIGGER synthetic_pause_fail');
        await WorkoutClock.retryPending();
        expect(WorkoutClock.saveError.value, isNull);
        WorkoutClock.current = null;
        final cold = WorkoutClock.read(id, start);
        expect(
          cold.pausedAt!.millisecondsSinceEpoch,
          c.pausedAt!.millisecondsSinceEpoch,
        );
        expect(cold.activeSeconds(start.add(const Duration(minutes: 10))), 300);
        expect(c.activeSeconds(start.add(const Duration(minutes: 10))), 300);
      } finally {
        WorkoutClock.current = null;
      }
    },
  );
}
