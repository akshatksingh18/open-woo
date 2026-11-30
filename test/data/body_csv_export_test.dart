// Authored Body manifests/pixels and real SQLite transactions. No health export
// or personal image is used; rejected/rolled-back imports keep existing evidence.
import 'package:flutter_test/flutter_test.dart';
import 'package:open_woo/data/body_log.dart';
import 'package:open_woo/data/db.dart';
import '../support/coverage_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => coverageStore('body-csv-export', fresh: true));
  setUp(resetCoverageStore);
  tearDownAll(LocalDb.close);

  test(
    'Body CSV joins tape-only dates and converts kg without fabricating absent sites',
    () async {
      await BodyLogDb.putWeight('2021-04-06', 70, 'kg', historyOnly: true);
      await BodyLogDb.putMeasure(
        BodyMeasure(
          id: 'authored-older',
          date: '2021-04-06',
          recordedAt: DateTime(2021, 4, 6, 8),
          inches: {'waistNavel': 33},
        ),
      );
      await BodyLogDb.putMeasure(
        BodyMeasure(
          id: 'authored-newer',
          date: '2021-04-06',
          recordedAt: DateTime(2021, 4, 6, 10),
          inches: {'waistNavel': 32},
        ),
      );
      await BodyLogDb.putMeasure(
        BodyMeasure(
          id: 'authored-tape-only',
          date: '2021-04-07',
          recordedAt: DateTime(2021, 4, 7, 10),
          inches: {'neck': 15},
        ),
      );
      final db = await LocalDb.instance;
      final weights = await db.query('body_weight_reading');
      final tape = await db.query('body_measure');
      final lines = (await BodyLogDb.csv()).trimRight().split('\n');
      expect(lines, hasLength(3));
      expect(lines[1].split(','), [
        '2021-04-06',
        '154.32',
        '32',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
      ]);
      expect(lines[2].split(','), [
        '2021-04-07',
        '',
        '',
        '',
        '',
        '15',
        '',
        '',
        '',
        '',
      ]);
      expect(await db.query('body_weight_reading'), weights);
      expect(await db.query('body_measure'), tape);
    },
  );

  test(
    'Body actual validation errors retain their explanation for the caller',
    () async {
      await expectLater(
        BodyLogDb.putWeight('2021-04-06', -1, 'kg'),
        throwsA(
          isA<BodyLogError>().having(
            (e) => e.toString(),
            'message',
            isNot(contains('Instance of')),
          ),
        ),
      );
      expect(await BodyLogDb.weights(), isEmpty);
      expect(
        await (await LocalDb.instance).query('body_weight_reading'),
        isEmpty,
      );
    },
  );
}
