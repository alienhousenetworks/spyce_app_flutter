import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/features/confessions/confession_compose_sheet.dart';

void main() {
  testWidgets('writing a confession offers no card colour', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: ConfessionComposePage(onSubmit: (_) async => true)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('Crimson Velvet'), findsNothing);
    expect(find.byTooltip('Obsidian Noir'), findsNothing);
  });
}
