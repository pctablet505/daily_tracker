import 'dart:async';

import 'package:daily_tracker/core/day_key.dart';
import 'package:daily_tracker/data/database.dart';
import 'package:daily_tracker/data/models.dart';
import 'package:daily_tracker/data/repository.dart';
import 'package:daily_tracker/services/photo_picker.dart';
import 'package:daily_tracker/state/actions.dart';
import 'package:daily_tracker/state/providers.dart';
import 'package:daily_tracker/ui/home_box.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
    List<Habit> extraHabits = const [],
    bool whichSlipped = false,
    DayKey day = sun,
    Entry? logged,
    String? photo = '/tmp/taken.jpg',
    bool lockOn = false,
    MethodChannel channel = homeBoxChannel,
    Database Function(Database realDb)? wrapDb,
    Future<void> Function(Database db)? onClose,
  }) async {
    final realDb = (await tester.runAsync(
      () => openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath),
    ))!;
    addTearDown(() => tester.runAsync(realDb.close));
    final db = wrapDb == null ? realDb : wrapDb(realDb);
    repo = HabitRepository(realDb);
    SharedPreferences.setMockInitialValues(lockOn ? {'lockOn': true} : {});
    final prefs = await SharedPreferences.getInstance();
    tester.view
      ..physicalSize = const Size(1080, 2340)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    closed = 0;
    asked = [];
    await tester.runAsync(() async {
      await repo.addHabit(h);
      for (final extra in extraHabits) {
        await repo.addHabit(extra);
      }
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
          close: () async {
            if (onClose != null) await onClose(db);
            closed++;
          },
          channel: channel,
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

  testWidgets(
    'clearing a saved note and leaving takes nothing away; fixing a typo in '
    'the middle is kept',
    (tester) async {
      await open(
        tester,
        habit('journal', logType: LogType.note),
        day: sat,
        logged: entry(
          'journal',
          sat,
        ).copyWith(note: () => 'Slapt well, no dreams'),
      );
      await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      // Emptying the box and leaving must not erase a saved note.
      await tester.enterText(find.byType(TextField), '   ');
      await leave(tester);
      expect((await stored(tester, sat))?.note, 'Slapt well, no dreams');

      // Fixing a typo in the middle of a saved note must be preserved on leave.
      await tester.enterText(find.byType(TextField), 'Slept well, no dreams');
      await leave(tester);
      expect((await stored(tester, sat))?.note, 'Slept well, no dreams');

      // Subsequent edits keep saving as long as nobody else changed the row.
      await tester.enterText(
        find.byType(TextField),
        'Slept well, no dreams. Up at six',
      );
      await leave(tester);
      expect(
        (await stored(tester, sat))?.note,
        'Slept well, no dreams. Up at six',
      );
    },
  );

  testWidgets(
    'an older box never overwrites a newer note saved elsewhere on leave',
    (tester) async {
      await open(
        tester,
        habit('journal', logType: LogType.note),
        day: sat,
        logged: entry('journal', sat).copyWith(note: () => 'Slept well'),
      );
      await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      // Simulate the main app saving a newer note while this box stayed open.
      await tester.runAsync(
        () => repo.setEntry(
          entry('journal', sat).copyWith(note: () => 'Slept well, ran 5k'),
        ),
      );

      // Even editing the old box and leaving must not clobber the newer note.
      await tester.enterText(find.byType(TextField), 'Slept well, tired');
      await leave(tester);
      expect((await stored(tester, sat))?.note, 'Slept well, ran 5k');
    },
  );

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

  // ---- Hardening regressions (Fixes 1, 3, 4, 5) ----

  testWidgets('App Lock on refuses habit box and closes without marking seen', (
    tester,
  ) async {
    await open(
      tester,
      habit('journal', logType: LogType.note),
      day: sat,
      logged: entry('journal', sat).copyWith(note: () => 'Private note'),
      lockOn: true,
    );
    await until(tester, () => closed == 1);
    expect(find.text('Habit journal'), findsNothing);
    expect(find.text('Private note'), findsNothing);
    expect(await tester.runAsync(repo.seenDays), isEmpty);
  });

  testWidgets('App Lock on refuses slip sheet and closes cleanly', (
    tester,
  ) async {
    await open(
      tester,
      stayClear('sugar'),
      whichSlipped: true,
      day: sat,
      lockOn: true,
    );
    await until(tester, () => closed == 1);
    expect(find.text('Which one?'), findsNothing);
    expect(find.text('Habit sugar'), findsNothing);
    expect(await tester.runAsync(repo.seenDays), isEmpty);
  });

  testWidgets(
    'enabling App Lock while backgrounded closes an open box on resume',
    (tester) async {
      await open(
        tester,
        habit('journal', logType: LogType.note),
        day: sat,
        logged: entry('journal', sat).copyWith(note: () => 'Secret note'),
      );
      await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      void phone(AppLifecycleState s) =>
          tester.binding.handleAppLifecycleStateChanged(s);
      addTearDown(() {
        phone(AppLifecycleState.inactive);
        phone(AppLifecycleState.resumed);
      });
      phone(AppLifecycleState.inactive);
      phone(AppLifecycleState.hidden);
      // App Lock turned on in the main app while this box was in the background.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('lockOn', true);

      phone(AppLifecycleState.inactive);
      phone(AppLifecycleState.resumed);
      await until(tester, () => closed == 1);
      expect(find.text('Secret note'), findsNothing);
    },
  );

  Future<Object?> sendPlatformOpen(
    WidgetTester tester,
    MethodChannel channel,
    Map<String, String> args,
  ) async {
    const codec = StandardMethodCodec();
    final completer = Completer<Object?>();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall('open', args)),
      (reply) => completer.complete(
        reply == null ? null : codec.decodeEnvelope(reply),
      ),
    );
    return completer.future;
  }

  testWidgets(
    'pending onLeave note write is awaited before close() / db.close() runs',
    (tester) async {
      final gate = Completer<void>();
      final started = Completer<void>();
      var armGate = false;
      var saveFinished = false;

      await open(
        tester,
        habit('journal', logType: LogType.note),
        day: sat,
        wrapDb: (realDb) => _GatedDatabase(
          realDb,
          shouldGate: () => armGate,
          onStart: () {
            if (!started.isCompleted) started.complete();
          },
          gate: gate.future,
          onDone: () => saveFinished = true,
        ),
        onClose: (db) async {
          expect(
            saveFinished,
            isTrue,
            reason: 'onLeave write must finish before db.close()',
          );
          final saved = (await repo.entries(from: sat, to: sat)).firstOrNull;
          expect(saved?.note, 'Unsaved draft');
          await db.close();
        },
      );
      await until(tester, () => find.byType(TextField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      armGate = true;
      await tester.enterText(find.byType(TextField), 'Unsaved draft');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      addTearDown(() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });
      await tester.runAsync(() => started.future);

      // Dismiss the bottom sheet while the onLeave DB write is still in flight.
      Navigator.of(
        tester.element(find.byType(TextField)),
        rootNavigator: true,
      ).pop();
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();

      expect(saveFinished, isFalse);
      expect(
        closed,
        0,
        reason: 'close() / db.close() must wait for the in-flight onLeave write',
      );

      gate.complete();
      await until(tester, () => closed == 1);
      expect(saveFinished, isTrue);
    },
  );

  testWidgets(
    'a queued onNewIntent target returned by ready replaces the initial target',
    (tester) async {
      const channel = MethodChannel('daily_tracker/home_box_test_ready');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'ready') {
          return {'habit': 'journal', 'day': '$sat'};
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await open(
        tester,
        habit('weigh', logType: LogType.number),
        extraHabits: [habit('journal', logType: LogType.note)],
        day: sun,
        channel: channel,
      );
      await until(tester, () => find.text('Habit journal').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text('Habit weigh'), findsNothing);
      expect(closed, 0);

      await tester.enterText(find.byType(TextField), 'Switched early');
      await tester.pump();
      await tester.tap(find.text('Save note'));
      await until(tester, () => closed == 1);
      expect((await stored(tester, sat))?.note, 'Switched early');
    },
  );

  testWidgets(
    'onNewIntent via MethodChannel swaps to another habit without closing',
    (tester) async {
      const channel = MethodChannel('daily_tracker/home_box_test_open');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async => null);
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await open(
        tester,
        habit('weigh', logType: LogType.number),
        extraHabits: [habit('journal', logType: LogType.note)],
        day: sat,
        channel: channel,
      );
      await until(tester, () => find.text('Habit weigh').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(closed, 0);

      // Simulate native HomeBoxActivity.onNewIntent sending a new habit over the channel.
      final accepted = await sendPlatformOpen(tester, channel, {
        'habit': 'journal',
        'day': '$sat',
      });
      expect(accepted, isTrue);

      await until(tester, () => find.text('Habit journal').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text('Habit weigh'), findsNothing);
      expect(closed, 0, reason: 'switching targets must not close the activity');

      await tester.enterText(find.byType(TextField), 'Routed cleanly');
      await tester.pump();
      await tester.tap(find.text('Save note'));
      await until(tester, () => closed == 1);
      expect((await stored(tester, sat))?.note, 'Routed cleanly');
    },
  );

  testWidgets(
    'reopening the same habit via MethodChannel reloads newer note from DB',
    (tester) async {
      const channel = MethodChannel('daily_tracker/home_box_test_reload');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async => null);
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await open(
        tester,
        habit('journal', logType: LogType.note),
        day: sat,
        logged: entry('journal', sat).copyWith(note: () => 'Original'),
        channel: channel,
      );
      await until(tester, () => find.text('Original').evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      // Main app saves a newer note while the box was left behind.
      await tester.runAsync(
        () => repo.setEntry(
          entry('journal', sat).copyWith(note: () => 'Saved in main app'),
        ),
      );

      final accepted = await sendPlatformOpen(tester, channel, {
        'habit': 'journal',
        'day': '$sat',
      });
      expect(accepted, isTrue);

      await until(
        tester,
        () => find.text('Saved in main app').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      expect(closed, 0);
    },
  );

  test('logNoteIfUnchanged updates only on CAS match and preserves fields', () async {
    final db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    addTearDown(db.close);
    final r = HabitRepository(db);
    final h = await r.addHabit(habit('journal', logType: LogType.note));
    await r.setEntry(
      Entry(
        habitId: h.id,
        day: sat,
        state: EntryState.done,
        value: 5,
        note: 'Slapt well',
        photoPath: 'pic.jpg',
        loggedAt: DateTime.utc(2026, 10, 10, 8),
      ),
    );
    final actions = HabitActions(
      repo: r,
      photos: NoPhotos(),
      now: () => DateTime.utc(2026, 10, 10, 9),
      newId: () => 'id',
    );

    // Mismatched expectedNote is refused.
    expect(
      await actions.logNoteIfUnchanged(
        h,
        sat,
        'Stale overwrite',
        expectedNote: 'Different',
      ),
      isFalse,
    );
    expect((await r.entries(habitId: h.id)).single.note, 'Slapt well');

    // Matching expectedNote succeeds and preserves value & photoPath.
    expect(
      await actions.logNoteIfUnchanged(
        h,
        sat,
        'Slept well',
        expectedNote: 'Slapt well',
      ),
      isTrue,
    );
    final updated = (await r.entries(habitId: h.id)).single;
    expect(updated.note, 'Slept well');
    expect(updated.value, 5);
    expect(updated.photoPath, 'pic.jpg');
  });
}

final class _GatedDatabase extends Fake implements Database {
  _GatedDatabase(
    this._inner, {
    required this.shouldGate,
    required this.onStart,
    required this.gate,
    required this.onDone,
  });

  final Database _inner;
  final bool Function() shouldGate;
  final VoidCallback onStart;
  final Future<void> gate;
  final VoidCallback onDone;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) => _inner.query(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
  );

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _inner.insert(
    table,
    values,
    nullColumnHack: nullColumnHack,
    conflictAlgorithm: conflictAlgorithm,
  );

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) async {
    final gated = shouldGate();
    if (gated) {
      onStart();
      await gate;
    }
    final result = await _inner.transaction(action, exclusive: exclusive);
    if (gated) onDone();
    return result;
  }

  @override
  Future<void> close() => _inner.close();
}
