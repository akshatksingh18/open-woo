// Existing import/read contracts preserve source bytes and unrelated history.
import 'package:flutter_test/flutter_test.dart';
import 'package:open_woo/data/calculation_store.dart';
import 'package:open_woo/data/db.dart';
import 'package:open_woo/data/lift_log.dart';
import '../support/coverage_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => coverageStore('lift-legacy-format-recovery'));
  setUp(resetCoverageStore);
  tearDownAll(LocalDb.close);

  // Fallback templates deliberately allocate fresh IDs. Their contract is the
  // names,order,load meanings and setup notes,not a stable persisted identity.
  List<Map<String, Object?>> splitContents(List<LiftSplit> splits) => [
    for (final s in splits)
      {
        'name': s.name,
        'exercises': [
          for (final e in s.exercises)
            {
              'name': e.name,
              'loadMode': e.loadMode.name,
              'equipmentNote': e.equipmentNote,
            },
        ],
      },
  ];

  for (final raw in ['{authored-invalid', '{}', '[null]', '0']) {
    test(
      'corrupt retained split shape $raw reads a fallback without overwriting the recovery anchor',
      () async {
        await CalculationStore.write(LiftLogDb.splitsKey, raw);
        final baseline = await MetricSeriesStore.baseline(
          'calculation:${LiftLogDb.splitsKey}',
        );
        final expected = splitContents(LiftSplit.starting);
        for (var reopening = 0; reopening < 2; reopening++) {
          final splits = await LiftLogDb.splits();
          expect(splitContents(splits), expected);
          expect(splits.map((s) => s.id).toSet(), hasLength(splits.length));
          expect(splits.every((s) => s.id.isNotEmpty), true);
          expect(await CalculationStore.read(LiftLogDb.splitsKey), raw);
          expect(
            await MetricSeriesStore.baseline(
              'calculation:${LiftLogDb.splitsKey}',
            ),
            baseline,
          );
          expect(await (await LocalDb.instance).query('lift_log'), isEmpty);
        }
      },
    );
  }
}
