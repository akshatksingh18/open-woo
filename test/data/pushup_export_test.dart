// The pushup JSON export holds finished days only, plus the settings.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_woo/data/db.dart';
import 'package:open_woo/data/lift_log.dart';
import 'package:open_woo/data/pushups.dart';

import '../support/coverage_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => coverageStore('pushup-export', fresh: true));
  setUp(resetCoverageStore);
  tearDownAll(LocalDb.close);

  test(
    'the export keeps finished sessions and leaves out active ones',
    () async {
      for (final state in [PushupState.ended, PushupState.paused]) {
        await PushupDb.save(
          PushupSession(
            id: 'authored-${state.name}',
            day: '2021-04-0${state.index + 1}',
            started: DateTime(2021, 4, 6, 9),
            interval: 45,
            state: state,
          ),
        );
      }
      await PushupDb.setGoal(12);
      final out =
          jsonDecode(await exportPushupBackup()) as Map<String, dynamic>;
      expect(out['version'], 1);
      expect(
        [for (final s in out['sessions'] as List) (s as Map)['id']],
        ['authored-ended'],
      );
      expect((out['settings'] as Map)['goal'], 12);
    },
  );

  test('a lift error reads as its message', () {
    expect('${LiftLogError.emptySplitName}', 'Give the split a name.');
  });
}
