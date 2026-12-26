import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/day_key.dart';
import '../data/models.dart';
import '../logic/today_view.dart';
import '../services/photo_picker.dart';
import '../state/providers.dart';
import '../state/settings.dart';
import 'sheets/entry_sheets.dart';
import 'theme/theme.dart';

/// Channel between `HomeBoxActivity` and [HomeBoxApp] for routing `onNewIntent`
/// targets cleanly without killing and restarting the activity.
const homeBoxChannel = MethodChannel('daily_tracker/home_box');

/// Reads the persisted App Lock setting fresh from the phone's preferences
/// (matching `HomeDay.isLocked` on Android and `Settings.lockOn` in the app).
Future<bool> isHomeBoxLocked(SharedPreferences prefs) async {
  await prefs.reload();
  return Settings.read(prefs).lockOn;
}

typedef _BoxTarget = ({String? habitId, DayKey day});

/// What a line of the home-screen list opens: the box or the camera of one
/// habit, or the question which habit slipped, and nothing else of the app.
class HomeBoxApp extends ConsumerStatefulWidget {
  const HomeBoxApp({
    super.key,
    required this.habitId,
    required this.day,
    required this.close,
    this.channel = homeBoxChannel,
  });

  /// Null asks which of the habits to stay clear of slipped.
  final String? habitId;

  /// The day the list showed when it was tapped.
  final DayKey day;

  /// Ends the window.
  final Future<void> Function() close;

  /// Platform channel for receiving new widget tap targets while open.
  final MethodChannel channel;

  @override
  ConsumerState<HomeBoxApp> createState() => _HomeBoxAppState();
}

class _HomeBoxAppState extends ConsumerState<HomeBoxApp> {
  final _locked = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _locked.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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
      builder: (context, child) => ValueListenableBuilder<bool>(
        valueListenable: _locked,
        builder: (_, locked, child) => Offstage(offstage: locked, child: child),
        child: child,
      ),
      home: _HomeBox(
        habitId: widget.habitId,
        day: widget.day,
        close: widget.close,
        channel: widget.channel,
        locked: _locked,
      ),
    );
  }
}

class _HomeBox extends ConsumerStatefulWidget {
  const _HomeBox({
    required this.habitId,
    required this.day,
    required this.close,
    required this.channel,
    required this.locked,
  });
  final String? habitId;
  final DayKey day;
  final Future<void> Function() close;
  final MethodChannel channel;
  final ValueNotifier<bool> locked;

  @override
  ConsumerState<_HomeBox> createState() => _HomeBoxState();
}

class _HomeBoxState extends ConsumerState<_HomeBox> {
  _BoxTarget? _nextTarget;
  Future<void> _pendingSave = Future<void>.value();
  bool _acceptingTargets = true;
  bool _closing = false;
  bool _lockedOut = false;
  int _lockCheckEpoch = 0;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _nextTarget = (habitId: widget.habitId, day: widget.day);
    widget.channel.setMethodCallHandler(_handleChannelCall);
    _lifecycle = AppLifecycleListener(
      onInactive: _coverWhileUnverified,
      onHide: _coverWhileUnverified,
      onResume: () => unawaited(_recheckLock()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    widget.channel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<bool> _isLocked() => isHomeBoxLocked(ref.read(sharedPrefsProvider));

  _BoxTarget? _parseTarget(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final habit = raw['habit'];
    final dayText = raw['day'];
    if (habit is! String || dayText is! String) return null;
    final day = DayKey.tryParse(dayText);
    if (day == null) return null;
    return (habitId: habit.isEmpty ? null : habit, day: day);
  }

  void _popOpenRoutes() {
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
  }

  void _coverWhileUnverified() {
    if (_closing || _lockedOut || !mounted) return;
    _lockCheckEpoch++;
    widget.locked.value = true;
  }

  Future<Object?> _handleChannelCall(MethodCall call) async {
    if (call.method != 'open') return null;
    if (!_acceptingTargets || _closing || _lockedOut || !mounted) return false;
    final target = _parseTarget(call.arguments);
    if (target == null) return false;
    _nextTarget = target;
    _popOpenRoutes();
    return true;
  }

  Future<void> _recheckLock() async {
    if (_closing || _lockedOut || !mounted) return;
    final epoch = ++_lockCheckEpoch;
    widget.locked.value = true;
    if (await _isLocked()) {
      _lockedOut = true;
      _acceptingTargets = false;
      _nextTarget = null;
      widget.locked.value = true;
      _popOpenRoutes();
    } else if (mounted &&
        !_closing &&
        !_lockedOut &&
        _lockCheckEpoch == epoch) {
      widget.locked.value = false;
    }
  }

  void _enqueueSave(Future<void> Function() save) {
    if (_closing || _lockedOut) return;
    final next = _pendingSave.then((_) async {
      if (_closing || _lockedOut) return;
      await save();
    });
    _pendingSave = next.catchError(
      (Object e) => debugPrint('The box draft could not save: $e'),
    );
  }

  Future<void> _drainPendingSaves() async {
    while (true) {
      final pending = _pendingSave;
      await pending;
      if (identical(_pendingSave, pending)) break;
    }
  }

  Future<void> _run() async {
    try {
      // Tell native we can accept onNewIntent targets, and pick up any intent
      // that arrived while the Flutter engine was still starting.
      try {
        final queued = _parseTarget(
          await widget.channel.invokeMethod<Object?>('ready'),
        );
        if (queued != null) _nextTarget = queued;
      } on MissingPluginException {
        // Tests and platforms without the native activity channel.
      }

      while (mounted) {
        await _drainPendingSaves();
        if (_lockedOut || await _isLocked()) {
          _lockedOut = true;
          _acceptingTargets = false;
          _nextTarget = null;
          widget.locked.value = true;
          break;
        }
        final target = _nextTarget;
        if (target == null) {
          _acceptingTargets = false;
          break;
        }
        _nextTarget = null;
        await _showTarget(target);
      }
    } catch (e) {
      _acceptingTargets = false;
      debugPrint('The box could not save: $e');
      if (mounted && !_lockedOut && !await _isLocked()) {
        await _say('That did not save. Try again.');
      }
    } finally {
      _acceptingTargets = false;
      await _drainPendingSaves();
      _closing = true;
      await widget.close();
    }
  }

  Future<void> _showTarget(_BoxTarget target) async {
    // Reload from SQLite so edits made in the main app while this window was
    // in the background are always shown.
    ref.invalidate(ledgerProvider);
    // Whoever opens a box has looked at the day, as in the app.
    await ref.read(actionsProvider).markSeen(target.day);
    final view = buildTodayView(
      await ref.read(ledgerProvider.future),
      target.day,
      today: ref.read(todayProvider),
    );
    if (!mounted || _lockedOut || _nextTarget != null) return;
    if (await _isLocked()) {
      _lockedOut = true;
      _acceptingTargets = false;
      _nextTarget = null;
      widget.locked.value = true;
      return;
    }
    if (!mounted || _lockedOut || _nextTarget != null) return;
    if (target.habitId == null) return await _slip(view.stayClear, target.day);
    final row = [
      ...view.toDo,
      ...view.finished,
    ].where((r) => r.habit.id == target.habitId).firstOrNull;
    if (row != null) await _log(row, target.day);
  }

  Future<void> _slip(List<HabitRow> rows, DayKey day) async {
    final which = await showSlipSheet(
      context,
      habits: [for (final r in rows) r.habit],
      slipped: {
        for (final r in rows)
          if (r.kind == RowKind.slipped) r.habit.id,
      },
    );
    if (which != null && !_lockedOut && !await _isLocked()) {
      await ref.read(actionsProvider).slip(which, day);
    }
  }

  Future<void> _log(HabitRow row, DayKey day) async {
    final h = row.habit;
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
        if (amount != null && !_lockedOut && !await _isLocked()) {
          await actions.logNumber(h, day, amount);
        }
      case LogType.note:
        final initialTrimmed = row.entry?.note?.trim();
        var expectedNote = initialTrimmed == null || initialTrimmed.isEmpty
            ? null
            : initialTrimmed;
        final text = await showNoteSheet(
          context,
          habit: h,
          day: day,
          today: today,
          current: row.entry?.note,
          // Awaited before db.close(); CAS avoids overwriting newer edits.
          onLeave: (draft) => _enqueueSave(() async {
            if (await _isLocked()) return;
            final saved = await actions.logNoteIfUnchanged(
              h,
              day,
              draft,
              expectedNote: expectedNote,
            );
            if (saved) expectedNote = draft.trim();
          }),
        );
        if (text != null) {
          await _drainPendingSaves();
          if (!_lockedOut && !await _isLocked()) {
            await actions.logNote(h, day, text);
          }
        }
      case LogType.photo:
        // Straight to the camera, unless there is a photo to replace or remove.
        final choice = row.entry?.photoPath == null
            ? PhotoChoice.camera
            : await showPhotoSheet(context, habit: h, hasPhoto: true);
        if (choice == null || _lockedOut || await _isLocked()) return;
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
          if (mounted && !_lockedOut && !await _isLocked()) {
            await _say(
              choice == PhotoChoice.camera
                  ? 'The camera is not available.'
                  : 'Could not open the gallery.',
            );
          }
          return;
        }
        if (path != null && !_lockedOut && !await _isLocked()) {
          await actions.logPhoto(h, day, path);
        }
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
