import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/day_key.dart';
import '../data/models.dart';
import '../logic/today_view.dart';
import '../services/photo_picker.dart';
import '../state/providers.dart';
import '../state/settings.dart';
import 'sheets/entry_sheets.dart';
import 'theme/theme.dart';

/// What a line of the home-screen list opens: the box or the camera of one
/// habit, or the question which habit slipped, and nothing else of the app.
class HomeBoxApp extends ConsumerWidget {
  const HomeBoxApp({
    super.key,
    required this.habitId,
    required this.day,
    required this.close,
  });

  /// Null asks which of the habits to stay clear of slipped.
  final String? habitId;

  /// The day the list showed when it was tapped.
  final DayKey day;

  /// Ends the window.
  final Future<void> Function() close;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ThemeData theme(Brightness b) {
      final t = buildTheme(b);
      // The window dims the home screen itself, before Flutter has started.
      return t.copyWith(
        bottomSheetTheme: t.bottomSheetTheme.copyWith(
          modalBarrierColor: Colors.transparent,
        ),
      );
    }

    return MaterialApp(
      title: 'Daily Tracker',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      themeMode: switch (ref.watch(settingsProvider.select((s) => s.theme))) {
        ThemeChoice.system => ThemeMode.system,
        ThemeChoice.light => ThemeMode.light,
        ThemeChoice.dark => ThemeMode.dark,
      },
      home: _HomeBox(habitId: habitId, day: day, close: close),
    );
  }
}

class _HomeBox extends ConsumerStatefulWidget {
  const _HomeBox({
    required this.habitId,
    required this.day,
    required this.close,
  });
  final String? habitId;
  final DayKey day;
  final Future<void> Function() close;

  @override
  ConsumerState<_HomeBox> createState() => _HomeBoxState();
}

class _HomeBoxState extends ConsumerState<_HomeBox> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  Future<void> _run() async {
    try {
      // Whoever opens a box has looked at the day, as in the app.
      await ref.read(actionsProvider).markSeen(widget.day);
      final view = buildTodayView(
        await ref.read(ledgerProvider.future),
        widget.day,
        today: ref.read(todayProvider),
      );
      if (!mounted) return;
      if (widget.habitId == null) return await _slip(view.stayClear);
      final row = [
        ...view.toDo,
        ...view.finished,
      ].where((r) => r.habit.id == widget.habitId).firstOrNull;
      if (row != null) await _log(row);
    } catch (e) {
      debugPrint('The box could not save: $e');
      if (mounted) await _say('That did not save. Try again.');
    } finally {
      await widget.close();
    }
  }

  Future<void> _slip(List<HabitRow> rows) async {
    final which = await showSlipSheet(
      context,
      habits: [for (final r in rows) r.habit],
      slipped: {
        for (final r in rows)
          if (r.kind == RowKind.slipped) r.habit.id,
      },
    );
    if (which != null) {
      await ref.read(actionsProvider).slip(which, widget.day);
    }
  }

  Future<void> _log(HabitRow row) async {
    final h = row.habit;
    final day = widget.day;
    final today = ref.read(todayProvider);
    final actions = ref.read(actionsProvider);
    switch (h.logType) {
      case LogType.tick:
        return; // Ticked in the list itself.
      case LogType.number:
        final amount = await showNumberSheet(
          context,
          habit: h,
          day: day,
          today: today,
          current: row.entry?.value,
          lastValue: row.lastValue,
        );
        if (amount != null) await actions.logNumber(h, day, amount);
      case LogType.note:
        final text = await showNoteSheet(
          context,
          habit: h,
          day: day,
          today: today,
          current: row.entry?.note,
          // A box that was left is not shown again.
          onLeave: (text) => unawaited(actions.logNote(h, day, text)),
        );
        if (text != null) await actions.logNote(h, day, text);
      case LogType.photo:
        // Straight to the camera, unless there is a photo to replace or remove.
        final choice = row.entry?.photoPath == null
            ? PhotoChoice.camera
            : await showPhotoSheet(context, habit: h, hasPhoto: true);
        if (choice == null) return;
        if (choice == PhotoChoice.remove) return actions.clear(h, day);
        final String? path;
        try {
          path = await ref.read(photoPickerProvider)(
            choice == PhotoChoice.camera
                ? PhotoSource.camera
                : PhotoSource.gallery,
            habitId: h.id,
            day: day,
          );
        } catch (_) {
          if (mounted) {
            await _say(
              choice == PhotoChoice.camera
                  ? 'The camera is not available.'
                  : 'Could not open the gallery.',
            );
          }
          return;
        }
        if (path != null) await actions.logPhoto(h, day, path);
    }
  }

  Future<void> _say(String message) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Close'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
