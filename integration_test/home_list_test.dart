import 'dart:math';

import 'package:daily_tracker/core/day_key.dart';
import 'package:daily_tracker/data/database.dart';
import 'package:daily_tracker/data/models.dart';
import 'package:daily_tracker/data/repository.dart';
import 'package:daily_tracker/data/stats.dart';
import 'package:daily_tracker/logic/logging.dart';
import 'package:daily_tracker/logic/today_view.dart';
import 'package:daily_tracker/ui/format.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Runs on a real Android device or emulator (Android 12 or newer). The list on
/// the home screen reads and writes the database without Flutter, so it has the
/// rules of the Today screen a second time, in Kotlin. Here both are given the
/// same random habits and days and must agree.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const platform = MethodChannel('daily_tracker/platform');
  const week = 7;
  final monday = DayKey.parse('2026-12-21');

  late Database db;
  late HabitRepository repo;

  T pick<T>(Random r, List<T> from) => from[r.nextInt(from.length)];

  Habit randomHabit(Random r, int i) {
    final created = monday.addDays(r.nextInt(week) - 3);
    return Habit(
      id: 'h$i',
      name: 'Habit ${r.nextInt(5)} of $i',
      kind: pick(r, HabitKind.values),
      logType: pick(r, LogType.values),
      avoidMode: pick(r, AvoidMode.values),
      unit: pick(r, [null, '', 'kg', 'glasses']),
      goal: pick(r, [null, 8, 2.5, 10000]),
      daysMask: 1 + r.nextInt(127),
      dayPart: pick(r, DayPart.values),
      // Equal places happen, for example after a restore.
      sortOrder: r.nextInt(6),
      createdDay: created,
      endDay: r.nextInt(4) == 0 ? created.addDays(r.nextInt(week) - 1) : null,
    );
  }

  Entry randomEntry(Random r, Habit h, DayKey day) => Entry(
    habitId: h.id,
    day: day,
    state: pick(r, EntryState.values),
    value: pick(r, [null, 0.25, 3, 71.8, 1234.5]),
    note: pick(r, [null, null, 'A note']),
    photoPath: pick(r, [null, null, 'photo.jpg']),
    loggedAt: DateTime.utc(2026, 12, 21, 8),
  );

  /// The order of the Today screen: part of the day, own order, name.
  int byPlace(HabitRow a, HabitRow b) {
    final part = a.habit.dayPart.index.compareTo(b.habit.dayPart.index);
    if (part != 0) return part;
    final order = a.habit.sortOrder.compareTo(b.habit.sortOrder);
    return order != 0 ? order : a.habit.name.compareTo(b.habit.name);
  }

  String? logged(HabitRow row) {
    final h = row.habit;
    final v = row.entry?.value;
    if (h.logType != LogType.number || v == null) return null;
    return h.goal != null && v < h.goal!
        ? '${formatAmount(v)} of ${formatAmountUnit(h.goal!, h.unit)}'
        : formatAmountUnit(v, h.unit);
  }

  /// A tap on the tick box of [h] in the list of [day], at the time [now].
  Future<void> tick(
    Habit h,
    DayKey day, {
    required bool done,
    required String now,
  }) => platform.invokeMethod<void>('homeTick', {
    'habit': h.id,
    'day': '$day',
    'done': done,
    'now': now,
  });

  setUp(() async {
    final path = p.join(await getDatabasesPath(), databaseFileName);
    await deleteDatabase(path);
    db = await openAppDatabase(databaseFactory, path);
    repo = HabitRepository(db);
  });

  tearDown(() async {
    final path = db.path;
    await db.close();
    await deleteDatabase(path);
  });

  testWidgets('the list shows what the Today screen shows', (tester) async {
    await tester.runAsync(() async {
      var lines = 0;
      for (var seed = 0; seed < 40; seed++) {
        final r = Random(seed);
        final habits = [for (var i = 0; i < 25; i++) randomHabit(r, i)];
        final days = monday.through(monday.addDays(week - 1)).toList();
        final entries = [
          for (final h in habits)
            for (final d in days)
              if (r.nextBool()) randomEntry(r, h, d),
        ];
        await repo.replaceAll(
          Snapshot(habits: habits, entries: entries, seenDays: {monday}),
        );
        final ledger = Ledger(
          habits: habits,
          entries: entries,
          seenDays: [monday],
        );
        for (final day in days) {
          final view = buildTodayView(ledger, day);
          final rows = [
            ...view.toDo,
            ...view.finished.where((x) => x.kind == RowKind.done),
          ]..sort(byPlace);
          final list = (await platform.invokeMapMethod<String, Object?>(
            'homeDay',
            {'day': '$day'},
          ))!;
          expect(
            {
              ...list,
              // Two habits of the same part, place and name may swap.
              'rows': {for (final x in list['rows']! as List) '$x'},
            },
            {
              'rows': {
                for (final x in rows)
                  '${[x.habit.id, x.habit.name, x.habit.logType.name, x.kind == RowKind.done, logged(x)]}',
              },
              'left': view.toDo.length,
              'avoiding': view.stayClear.length,
              'slips': view.stayClear
                  .where((x) => x.kind == RowKind.slipped)
                  .length,
              'hasHabits': view.hasAnyHabit,
            },
            reason: 'seed $seed, $day',
          );
          expect(
            [for (final x in list['rows']! as List) (x as List)[1]],
            [for (final x in rows) x.habit.name],
            reason: 'order, seed $seed, $day',
          );
          lines += rows.length;
        }
      }
      expect(lines, greaterThan(1000), reason: 'enough lines were compared');
    });
  });

  testWidgets('a tick in the list writes what a tick in the app writes', (
    tester,
  ) async {
    await tester.runAsync(() async {
      var changed = 0;
      for (var seed = 0; seed < 300; seed++) {
        final r = Random(seed);
        // Mostly yes/no habits: the only kind a tick may change.
        final any = randomHabit(r, seed);
        final h = r.nextInt(5) == 0 ? any : any.copyWith(logType: LogType.tick);
        final day = monday.addDays(r.nextInt(week));
        final before = r.nextInt(3) == 0 ? null : randomEntry(r, h, day);
        final done = r.nextBool();
        await repo.replaceAll(
          Snapshot(habits: [h], entries: [?before], seenDays: const {}),
        );
        await tick(h, day, done: done, now: '${day}T12:00:00Z');

        // Only a yes/no habit of that day has a tick box, and one that already
        // is as asked stays as it was.
        final hasBox =
            h.logType == LogType.tick && !h.tracksSlips && h.isActiveOn(day);
        final wasDone = before?.state == EntryState.done;
        final after = (await repo.entries()).firstOrNull;
        if (!hasBox || wasDone == done) {
          expect(after, before, reason: 'seed $seed');
        } else {
          final now = DateTime.now();
          final expected = tickEntry(h, day, before, now);
          expect(
            after?.copyWith(loggedAt: now),
            expected,
            reason: 'seed $seed',
          );
          if (after != null) {
            expect(now.difference(after.loggedAt).inMinutes, 0);
          }
          changed++;
        }
        expect(await repo.seenDays(), hasBox ? {day} : <DayKey>{});
      }
      expect(changed, greaterThan(50), reason: 'enough ticks were compared');
    });
  });

  // The list turns up to ten minutes after midnight. A phone that holds the app
  // back (battery use "Restricted") goes on showing the old day until a tap, and
  // that tap is about today.
  testWidgets('a tap on a list that shows a day long over changes nothing', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final h = Habit(
        id: 'h',
        name: 'Stretch',
        kind: HabitKind.build,
        logType: LogType.tick,
        createdDay: monday,
      );
      final ticked = Entry(
        habitId: h.id,
        day: monday,
        state: EntryState.done,
        loggedAt: DateTime.utc(2026, 12, 21, 8),
      );
      for (final (now, counts) in [
        ('2026-12-21T23:59:59Z', true),
        ('2026-12-22T00:14:59Z', true),
        ('2026-12-22T00:15:00Z', false),
        ('2026-12-23T09:00:00Z', false),
        ('2026-12-20T09:00:00Z', false), // The clock was set back.
      ]) {
        await repo.replaceAll(
          Snapshot(habits: [h], entries: [ticked], seenDays: const {}),
        );
        await tick(h, monday, done: false, now: now);
        expect(await repo.entries(), counts ? isEmpty : [ticked], reason: now);
      }
      final today = DayKey.fromDate(DateTime.now());
      for (final shown in [today, today.addDays(-3)]) {
        expect(
          await platform.invokeMethod<String>('homeBoxDay', {'day': '$shown'}),
          '$today',
          reason: 'a box opened from the list of $shown',
        );
      }
    });
  });
}
