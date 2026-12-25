import 'package:daily_tracker/core/day_key.dart';
import 'package:daily_tracker/data/database.dart';
import 'package:daily_tracker/data/models.dart';
import 'package:daily_tracker/data/repository.dart';
import 'package:daily_tracker/services/photo_picker.dart';
import 'package:daily_tracker/state/providers.dart';
import 'package:daily_tracker/ui/home_box.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../data/fixtures.dart';
import 'harness.dart';

/// The window a line of the home-screen list opens, over a real database.
void main() {
  setUpAll(loadAppFont);

  late HabitRepository repo;
  late int closed;
  late List<(PhotoSource, String?, DayKey?)> asked;

  /// Lets the database answer, then draws; the two take turns in a widget test.
  Future<void> until(WidgetTester tester, bool Function() ready) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(ready(), isTrue, reason: 'it never got there');
  }

  Future<void> open(
    WidgetTester tester,
    Habit h, {
    bool whichSlipped = false,
    DayKey day = sun,
    Entry? logged,
    String? photo = '/tmp/taken.jpg',
  }) async {
    final db = (await tester.runAsync(
      () => openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath),
    ))!;
    addTearDown(() => tester.runAsync(db.close));
    repo = HabitRepository(db);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view
      ..physicalSize = const Size(1080, 2340)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    closed = 0;
    asked = [];
    await tester.runAsync(() async {
      await repo.addHabit(h);
      if (logged != null) await repo.setEntry(logged);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          sharedPrefsProvider.overrideWithValue(prefs),
          clockProvider.overrideWithValue(() => DateTime(2026, 10, 11, 9)),
          photoStoreProvider.overrideWithValue(NoPhotos()),
          photoPickerProvider.overrideWithValue((s, {habitId, day}) async {
            asked.add((s, habitId, day));
            return photo;
          }),
        ],
        child: HomeBoxApp(
          habitId: whichSlipped ? null : h.id,
          day: day,
          close: () async => closed++,
        ),
      ),
    );
  }

  Future<Entry?> stored(WidgetTester tester, DayKey day) async =>
      (await tester.runAsync(() => repo.entries(from: day, to: day)))!
          .firstOrNull;

  testWidgets('a number line asks for the number, saves it for the day the '
      'list showed and closes', (tester) async {
    await open(tester, habit('weigh', logType: LogType.number), day: sat);
    await until(tester, () => find.text('Habit weigh').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(closed, 0);
    await tester.tap(find.text('7'));
    await tester.pump();
    await tester.tap(find.text('Save 7'));
    await until(tester, () => closed == 1);
    final e = await stored(tester, sat);
    expect((e?.state, e?.value), (EntryState.done, 7.0));
    expect(await stored(tester, sun), isNull);
  });

  testWidgets('a journal line keeps the note for the day the list showed', (
    tester,
  ) async {
    await open(tester, habit('journal', logType: LogType.note), day: sat);
    await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Slept well');
    await tester.pump();
    await tester.tap(find.text('Save note'));
    await until(tester, () => closed == 1);
    expect((await stored(tester, sat))?.note, 'Slept well');
    expect(await stored(tester, sun), isNull);
  });

  /// The Home button, or the screen going off, and back again.
  Future<void> leave(WidgetTester tester) async {
    void phone(AppLifecycleState s) =>
        tester.binding.handleAppLifecycleStateChanged(s);
    addTearDown(() => phone(AppLifecycleState.resumed));
    phone(AppLifecycleState.inactive);
    phone(AppLifecycleState.hidden);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    phone(AppLifecycleState.inactive);
    phone(AppLifecycleState.resumed);
  }

  testWidgets('leaving the box takes nothing away from a note that was saved', (
    tester,
  ) async {
    await open(
      tester,
      habit('journal', logType: LogType.note),
      day: sat,
      logged: entry(
        'journal',
        sat,
      ).copyWith(note: () => 'Slept well, no dreams'),
    );
    await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'Slept well');
    await leave(tester);
    expect((await stored(tester, sat))?.note, 'Slept well, no dreams');

    await tester.enterText(
      find.byType(TextField),
      'Slept well, no dreams. Up at six',
    );
    await leave(tester);
    expect(
      (await stored(tester, sat))?.note,
      'Slept well, no dreams. Up at six',
    );
  });

  testWidgets('a half-typed note is kept when you leave the box, because '
      'it is not shown again', (tester) async {
    await open(tester, habit('journal', logType: LogType.note), day: sat);
    await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    await leave(tester);
    expect(await stored(tester, sat), isNull, reason: 'nothing was typed');
    await tester.enterText(find.byType(TextField), 'Slapt w');
    await leave(tester);
    expect((await stored(tester, sat))?.note, 'Slapt w');
    // The screen went off and on: the box is still there, and typing goes on.
    await tester.enterText(find.byType(TextField), 'Slept well');
    await leave(tester);
    expect((await stored(tester, sat))?.note, 'Slept well');
    expect(find.text('Slept well'), findsOneWidget);
    expect(closed, 0);
  });

  testWidgets('"Save note" stays clear of the phone\'s navigation buttons', (
    tester,
  ) async {
    const bar = FakeViewPadding(bottom: 48 * 3);
    tester.view
      ..padding = bar
      ..viewPadding = bar;
    await open(tester, habit('journal', logType: LogType.note));
    await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    final save = tester.getRect(find.widgetWithText(FilledButton, 'Save note'));
    expect(save.bottom, lessThanOrEqualTo(780 - 48));
  });

  testWidgets('a photo line goes straight to the camera', (tester) async {
    await open(tester, habit('meal', logType: LogType.photo), day: sat);
    await until(tester, () => closed == 1);
    expect(asked, [(PhotoSource.camera, 'meal', sat)]);
    expect((await stored(tester, sat))?.photoPath, isNotNull);
    expect(await stored(tester, sun), isNull);
  });

  testWidgets(
    'a photo line that has its photo offers to replace or remove it',
    (tester) async {
      await open(
        tester,
        habit('meal', logType: LogType.photo),
        logged: Entry(
          habitId: 'meal',
          day: sun,
          state: EntryState.done,
          photoPath: 'old.jpg',
          loggedAt: DateTime.utc(2026, 10, 11),
        ),
      );
      await until(
        tester,
        () => find.text('Remove this photo').evaluate().isNotEmpty,
      );
      expect(asked, isEmpty);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove this photo'));
      await until(tester, () => closed == 1);
      expect(await stored(tester, sun), isNull);
    },
  );

  testWidgets('backing out writes no entry, but the day counts as looked at', (
    tester,
  ) async {
    await open(tester, habit('meal', logType: LogType.photo), photo: null);
    await until(tester, () => closed == 1);
    expect(await stored(tester, sun), isNull);
    expect(await tester.runAsync(repo.seenDays), {sun});
  });

  testWidgets('"I slipped" asks which one, and one tap logs it for the day '
      'the list showed', (tester) async {
    await open(tester, stayClear('sugar'), whichSlipped: true, day: sat);
    await until(tester, () => find.text('Which one?').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Habit sugar'));
    await until(tester, () => closed == 1);
    expect((await stored(tester, sat))?.state, EntryState.slipped);
    expect(await stored(tester, sun), isNull);
  });

  testWidgets('a wrong slip is taken back the same way', (tester) async {
    await open(
      tester,
      stayClear('sugar'),
      whichSlipped: true,
      logged: slip('sugar', sun),
    );
    await until(
      tester,
      () => find
          .text('Slipped today. Tap to take it back.')
          .evaluate()
          .isNotEmpty,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Habit sugar'));
    await until(tester, () => closed == 1);
    expect(await stored(tester, sun), isNull);
  });

  testWidgets('"None, close this" logs nothing', (tester) async {
    await open(tester, stayClear('sugar'), whichSlipped: true);
    await until(
      tester,
      () => find.text('None, close this').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('None, close this'));
    await until(tester, () => closed == 1);
    expect(await stored(tester, sun), isNull);
  });

  testWidgets('a habit deleted meanwhile only closes the window', (
    tester,
  ) async {
    await open(tester, habit('gone', logType: LogType.number, end: fri));
    await until(tester, () => closed == 1);
    expect(await stored(tester, sun), isNull);
  });
}
