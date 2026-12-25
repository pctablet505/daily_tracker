import 'package:daily_tracker/data/stats.dart';
import 'package:daily_tracker/state/providers.dart';
import 'package:daily_tracker/ui/screens/today_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../data/fixtures.dart';
import 'harness.dart';

const _label = 'Put this list on your home screen';
const _platform = MethodChannel('daily_tracker/platform');

/// The one button that puts the list on the phone's home screen.
void main() {
  setUpAll(loadAppFont);

  /// Shows Today on a phone that answers [state], and records what it is asked.
  Future<List<String>> pumpToday(
    WidgetTester tester,
    String Function()? state, {
    Ledger? ledger,
    double textScale = 1,
  }) async {
    final asked = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _platform,
      state == null
          ? null
          : (call) async {
              asked.add(call.method);
              return call.method == 'homeListState' ? state() : null;
            },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_platform, null));
    await pumpScreen(
      tester,
      const Scaffold(body: TodayScreen()),
      overrides: await baseOverrides(ledger: ledger ?? sampleLedger()),
      textScale: textScale,
    );
    return asked;
  }

  testWidgets('it asks the phone to add the list', (tester) async {
    final asked = await pumpToday(tester, () => 'absent');
    await tester.tap(find.text(_label));
    await tester.pump();
    expect(asked, contains('offerHomeList'));
  });

  for (final (phone, state) in [
    ('that already has the list', () => 'placed'),
    ('that cannot show it', () => 'unsupported'),
    ('with an older app beneath', null),
  ]) {
    testWidgets('a phone $phone gets no button', (tester) async {
      await pumpToday(tester, state);
      expect(find.text(_label), findsNothing);
    });
  }

  testWidgets('without habits there is no list to put anywhere', (
    tester,
  ) async {
    await pumpToday(
      tester,
      () => 'absent',
      ledger: Ledger(habits: const [], entries: const []),
    );
    expect(find.text(_label), findsNothing);
  });

  testWidgets('a past day shows no button: the list is always today', (
    tester,
  ) async {
    await pumpToday(tester, () => 'absent');
    ProviderScope.containerOf(tester.element(find.byType(TodayScreen)))
        .read(selectedDayProvider.notifier)
        .select(sat);
    await tester.pumpAndSettle();
    expect(find.text(_label), findsNothing);
  });

  testWidgets('once the list is there the button goes and the app says so', (
    tester,
  ) async {
    var state = 'absent';
    await pumpToday(tester, () => state);
    state = 'placed';
    ProviderScope.containerOf(tester.element(find.byType(TodayScreen)))
        .invalidate(homeListProvider);
    await tester.pumpAndSettle();
    expect(find.text(_label), findsNothing);
    expect(find.textContaining('is on the home screen'), findsOneWidget);
  });

  testWidgets('it fits at double text size on a small phone', (tester) async {
    final errors = await collectFrameworkErrors(
      () => pumpToday(tester, () => 'absent', textScale: 2),
    );
    expect(errors, isEmpty);
    expect(find.text(_label), findsOneWidget);
  });
}
