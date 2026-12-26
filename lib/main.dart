import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'app.dart';
import 'core/day_key.dart';
import 'data/database.dart';
import 'data/repository.dart';
import 'services/files.dart';
import 'services/lock.dart';
import 'services/notifications.dart';
import 'services/photo_picker.dart';
import 'services/photo_store.dart';
import 'state/lock_controller.dart';
import 'state/providers.dart';
import 'state/restored_setup.dart';
import 'ui/home_box.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dbDir = await getDatabasesPath();
  final db = await openAppDatabase(
    databaseFactory,
    p.join(dbDir, databaseFileName),
    removeLegacyIn: dbDir,
  );
  final prefs = await SharedPreferences.getInstance();
  await markSetUpIfHabitsExist(HabitRepository(db), prefs);
  final scheduler = LocalNotificationsScheduler();
  await scheduler.init();
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      sharedPrefsProvider.overrideWithValue(prefs),
      photoStoreProvider.overrideWithValue(await openPhotoStore()),
      reminderSchedulerProvider.overrideWithValue(scheduler),
      lockServiceProvider.overrideWithValue(
        LockService(
          prefs: prefs,
          biometrics: LocalAuthBiometrics(),
          now: DateTime.now,
        ),
      ),
    ],
  );
  unawaited(startServices(container, prefs));
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const DailyTrackerApp(),
    ),
  );
}

/// Started instead of [main] by HomeBoxActivity, in a window of its own beside
/// the app: a line of the home-screen list was tapped. [args] is the habit's id
/// (empty for "I slipped") and the day the list showed, then `again` when
/// Android had stopped the app behind the camera and now brings the window back.
@pragma('vm:entry-point')
Future<void> homeBox(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  final parsedDay = args.length >= 2 ? DayKey.tryParse(args[1]) : null;
  if (await isHomeBoxLocked(prefs) || parsedDay == null) {
    await notifyHomeBoxClosing(homeBoxChannel);
    await SystemNavigator.pop();
    return;
  }
  final db = await openAppDatabase(
    databaseFactory,
    p.join(await getDatabasesPath(), databaseFileName),
    // Closing the connection the open app shares would break the app.
    singleInstance: false,
  );
  var closed = false;
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await db.close();
    await SystemNavigator.pop();
  }

  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      sharedPrefsProvider.overrideWithValue(prefs),
      photoStoreProvider.overrideWithValue(await openPhotoStore()),
    ],
  );
  var initialHabitId = args[0].isEmpty ? null : args[0];
  var initialDay = parsedDay;
  if (args.length > 2 &&
      await recoverLostPhoto(
        prefs,
        lostPhoto: lostImagePickerPhoto,
        repo: container.read(repositoryProvider),
        actions: container.read(actionsProvider),
      )) {
    final queued = await pendingTargetAfterPhotoRecovery(homeBoxChannel);
    if (queued == null) return close();
    initialHabitId = queued.habitId;
    initialDay = queued.day;
  }
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: HomeBoxApp(
        habitId: initialHabitId,
        day: initialDay,
        close: close,
      ),
    ),
  );
}

/// The photos in the app's own folder. The picker leaves its own copy of each
/// photo in the cache, and the store removes it once the photo is stored.
Future<DiskPhotoStore> openPhotoStore() async => DiskPhotoStore(
  Directory(p.join((await getApplicationSupportDirectory()).path, 'media')),
  cache: await getTemporaryDirectory(),
);

/// The tidying a start does while the first screen shows: shared copies of
/// a backup that are old, the photo a pick that outlived the app was for,
/// then the stored photos nothing refers to.
Future<void> startServices(
  ProviderContainer container,
  SharedPreferences prefs, {
  Future<String?> Function() lostPhoto = lostImagePickerPhoto,
}) async {
  final actions = container.read(actionsProvider);
  await Future.wait([
    SystemFileService().clearOldShares(),
    recoverLostPhoto(
      prefs,
      lostPhoto: lostPhoto,
      repo: container.read(repositoryProvider),
      actions: actions,
    ).whenComplete(actions.sweepOrphanPhotos),
  ]);
}
