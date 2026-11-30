// Restart, import and backup regressions. Every input is synthetic.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:open_woo/compute/profile.dart';
import 'package:open_woo/data/body_log.dart';
import 'package:open_woo/data/db.dart';
import 'package:open_woo/data/local_repository_impl.dart';
import 'package:open_woo/data/media_backup.dart';
import 'package:open_woo/gps/workout_clock.dart';
import 'package:open_woo/import/backup_crypto.dart';
import 'package:open_woo/state/app_state.dart';
import 'package:open_woo/state/prefs.dart';
import 'package:open_woo/sync/file_log.dart';
import 'package:open_woo/ui2/onboarding/welcome.dart';
import '../support/root_path_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late Database db;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = Directory('build/restart-import-test').absolute;
    await root.create(recursive: true);
    LocalDb.dbName = p.join(root.path, 'synthetic.sqlite');
    await LocalDb.close();
    await databaseFactory.deleteDatabase(LocalDb.dbName);
    db = await LocalDb.instance;
  });
  setUp(() async {
    tmp = await Directory(
      'build/restart-import-test',
    ).absolute.createTemp('case-');
    PathProviderPlatform.instance = RootPathProvider(tmp.path);
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    WorkoutClock.current = null;
    await LocalDb.wipeAll();
  });
  tearDown(() async {
    await WorkoutClock.flushWrites();
    WorkoutClock.current = null;
    await FileLog.write('Synthetic test cleanup barrier');
    await tmp.delete(recursive: true);
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(LocalDb.dbName);
  });

  for (final oldClock in [false, true]) {
    test(
      'failed finish survives cold restart, including old stopped clock=$oldClock',
      () async {
        const id = 'synthetic-restart-save';
        const profile = Profile(
          ageYears: 30,
          weightKg: 70,
          heightCm: 175,
          sex: 'm',
        );
        final start = DateTime.now().subtract(
          Duration(hours: oldClock ? 9 : 0, minutes: 4),
        );
        final old = AppState.forTesting()..user = profile.toMap();
        old.repo = LocalRepositoryImpl(getProfileMap: () => old.user);
        await SessionStore.put({
          'id': id,
          'start_ts': start.millisecondsSinceEpoch ~/ 1000,
          'type': 'swimming',
          'status': 'live',
          'created_at': 1,
          'private': 1,
          'rpe': 7,
          'device_family': 'gen4',
        });
        final live = LiveWorkoutState(
          startTime: start,
          workoutId: id,
          targetKcal: 300,
          type: 'swimming',
          profile: profile,
          age: 30,
          restingHr: 60,
          hrMax: 190,
          met: 6,
        );
        for (var i = 0; i < 120; i++) {
          live.elapsed = Duration(seconds: i);
          live.accrueHr(i < 60 ? 140 : 150);
          live.zoneSeconds[3] += 1;
        }
        old.activeWorkout = live;
        final originalClock = WorkoutClock.begin(id, start, profile);
        originalClock.finish(start.add(const Duration(minutes: 4)));
        await WorkoutClock.flushWrites();
        await db.execute(
          "CREATE TRIGGER synthetic_finish_fail BEFORE INSERT ON sessions WHEN NEW.status='done' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
        );
        addTearDown(
          () => db.execute('DROP TRIGGER IF EXISTS synthetic_finish_fail'),
        );
        await expectLater(old.stopWorkout(), throwsA(anything));
        final trace = List.of(originalClock.results['hr'] as List);
        final zones = List.of(originalClock.results['zones'] as List);
        final expected = originalClock.pendingSession!;
        expect(trace.whereType<num>(), isNotEmpty);
        expect(expected['avg_hr'], isNotNull);
        expect(expected['strain'], isNotNull);
        old.dispose();
        WorkoutClock.current = null;
        // Simulate a new preference cache, not only a new AppState instance.
        await (await SharedPreferences.getInstance()).reload();
        final fresh = AppState.forTesting()..user = {'weight_kg': 90};
        fresh.repo = LocalRepositoryImpl(getProfileMap: () => fresh.user);
        addTearDown(fresh.dispose);
        await fresh.debugReconcileOrphanedLiveWorkout();
        expect(fresh.workoutAwaitingSave, true);
        expect(WorkoutClock.current!.profile!.weightKg, 70);
        expect(WorkoutClock.current!.pendingSession, expected);
        await db.execute('DROP TRIGGER synthetic_finish_fail');
        await fresh.stopWorkout();
        final after = WorkoutClock.read(id, start);
        final row = (await SessionStore.byId(id))!;
        for (final key in expected.keys) {
          expect(row[key], expected[key], reason: key);
        }
        expect(row['private'], 1);
        expect(row['rpe'], 7);
        expect(after.results['hr'], trace);
        expect(after.results['zones'], zones);
        expect(after.pendingSession, isNull);
        expect(fresh.activeWorkout, isNull);
      },
    );
  }

  test('concurrent publication cannot overwrite the winning photo', () async {
    final results = await Future.wait([
      for (final bytes in [
        [1, 2],
        [3, 4],
      ])
        BodyLogDb.addPhoto(
          bytes,
          date: '2026-09-02',
          pose: 'front',
          id: 'concurrent',
        ).then<Object>((v) => v, onError: (Object e) => e),
    ]);
    expect(results.whereType<BodyPhoto>(), hasLength(1));
    final file = await BodyLogDb.photoFile((await BodyLogDb.photos()).single);
    expect(await file.readAsBytes(), anyOf(equals([1, 2]), equals([3, 4])));
  });

  test('a refused photo row leaves no orphan image', () async {
    await db.execute(
      'CREATE TRIGGER refuse_photo BEFORE INSERT ON body_photo '
      "BEGIN SELECT RAISE(ABORT, 'synthetic refusal'); END",
    );
    try {
      await expectLater(
        BodyLogDb.addPhoto(
          [1, 2],
          date: '2026-09-02',
          pose: 'front',
          id: 'refused',
        ),
        throwsA(isA<DatabaseException>()),
      );
    } finally {
      await db.execute('DROP TRIGGER refuse_photo');
    }
    expect(await BodyLogDb.photos(), isEmpty);
    final folder = await BodyLogDb.photoDir();
    expect(folder.listSync(), isEmpty);
  });

  test(
    'media backup with zero images cannot restore dangling photo rows',
    () async {
      final photo = await BodyLogDb.addPhoto(
        [1, 2, 3],
        date: '2026-09-02',
        pose: 'front',
        id: 'synthetic_missing',
      );
      final snapshot = await DataExportStore.copy();
      final directory = await BodyLogDb.photoDir();
      await (await BodyLogDb.photoFile(photo)).delete();
      // Deliberately recreate the old malformed media payload, bypassing the
      // new export preflight. Restore must independently refuse it.
      final packed = await packMediaBackupWithCount(snapshot, directory.path);
      expect(packed.photos, 0);
      final sealed = File(p.join(tmp.path, 'missing.osbk'));
      await encryptBackupFile(
        File(packed.path),
        sealed,
        'synthetic passphrase',
        iterations: 1000,
        version: kBackupFormatVersionMedia,
      );
      await LocalDb.wipeAll();
      final app = AppState.forTesting();
      try {
        await expectLater(
          runImport(app, [
            sealed.path,
          ], askPassphrase: () async => 'synthetic passphrase'),
          throwsFormatException,
        );
        expect(await BodyLogDb.photos(), isEmpty);
      } finally {
        app.dispose();
      }
    },
  );
}
