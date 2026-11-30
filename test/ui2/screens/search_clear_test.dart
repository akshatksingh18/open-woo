// Search fields clear in one tap: the × appears only
// while there is text, and tapping it empties the field.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_woo/ui2/screens/journal_compose.dart' show WooTextField;
import 'package:open_woo/ui2/ui2.dart';

void main() {
  testWidgets('the clear button empties a search and hides again', (t) async {
    final q = TextEditingController();
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: WooTextField(controller: q, label: 'Search', clearable: true),
        ),
      ),
    );
    expect(find.bySemanticsLabel('Clear Search'), findsNothing);
    await t.enterText(find.byType(TextField), 'oats');
    await t.pump();
    expect(find.bySemanticsLabel('Clear Search'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Clear Search'));
    await t.pump();
    expect(q.text, isEmpty);
    expect(find.bySemanticsLabel('Clear Search'), findsNothing);
  });
}
