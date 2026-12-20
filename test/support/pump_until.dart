import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

Future<void> pumpUntil(WidgetTester tester, Finder finder) async {
  await pumpUntilCondition(tester, () => finder.evaluate().isNotEmpty);
  expect(finder, findsOneWidget);
}

// Feed parsing and WebView stubs can finish outside the fake widget clock.
// Yield to real work between frames and stop as soon as the UI is ready.
Future<void> pumpUntilCondition(
  WidgetTester tester,
  FutureOr<bool> Function() condition,
) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (await condition()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(await condition(), isTrue);
}
