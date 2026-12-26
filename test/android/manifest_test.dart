import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The notification plugin only works if the app declares its receivers; a
/// missing one fails silently on the phone (no reminder is ever shown), and no
/// other test can see it.
void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml')
      .readAsStringSync();

  for (final receiver in [
    'ScheduledNotificationReceiver',
    'ScheduledNotificationBootReceiver',
    'ActionBroadcastReceiver',
  ]) {
    test('the manifest declares $receiver', () {
      expect(
        manifest,
        contains(
          'android:name="com.dexterous.flutterlocalnotifications.$receiver"',
        ),
      );
    });
  }

  test('the boot receiver listens for a reboot, so reminders survive one', () {
    expect(manifest, contains('android.intent.action.BOOT_COMPLETED'));
    expect(manifest, contains('android.permission.RECEIVE_BOOT_COMPLETED'));
  });

  group('the list on the home screen', () {
    final receiver =
        RegExp(
          r'<receiver\s+android:name="\.HomeListReceiver".*?</receiver>',
          dotAll: true,
        ).firstMatch(manifest)?[0] ??
        '';

    test('is declared and told of a new clock, time zone, or app update', () {
      for (final action in [
        'android.appwidget.action.APPWIDGET_UPDATE',
        'android.intent.action.TIMEZONE_CHANGED',
        'android.intent.action.TIME_SET',
        'android.intent.action.MY_PACKAGE_REPLACED',
      ]) {
        expect(receiver, contains('"$action"'));
      }
    });

    test('is off below Android 12, which cannot show tick boxes there', () {
      String supported(String folder) =>
          RegExp(r'<bool name="home_list_supported">(\w+)</bool>').firstMatch(
            File('android/app/src/main/res/$folder/home_list.xml')
                .readAsStringSync(),
          )![1]!;
      expect(receiver, contains('android:enabled="@bool/home_list_supported"'));
      expect(supported('values'), 'false');
      expect(supported('values-v31'), 'true');
    });

    // By hand: use the app, go home, `adb shell am kill com.dailytracker.daily_tracker`,
    // tick a habit in the list, open the app. Without this line the page is blank.
    test('cannot take the number Android finds the app\'s page by', () {
      final start = File(
        'android/app/src/main/kotlin/com/dailytracker/daily_tracker/TrackerApplication.kt',
      ).readAsStringSync();
      final taken = start.indexOf(
        '= FlutterFragmentActivity.FRAGMENT_CONTAINER_ID',
      );
      expect(taken, isNonNegative);
      expect(taken, lessThan(start.indexOf('override fun onCreate()')));
    });
  });

  // By hand: tap a journal line in the list, type, press Home; write that note in
  // the app and save; tap the line again. The box must show what the app saved.
  test('a box that was left is not shown again with the text it had', () {
    final box = File(
      'android/app/src/main/kotlin/com/dailytracker/daily_tracker/HomeBoxActivity.kt',
    ).readAsStringSync();
    final onStop = box.split('override fun onStop()').last.split('}').first;
    expect(onStop, contains('left = true'));
    final sameLine = box.split('override fun onNewIntent(').last;
    expect(sameLine, contains('if (!left &&'));
  });

  test('HomeBoxActivity enforces App Lock, FLAG_SECURE, and MethodChannel routing', () {
    final box = File(
      'android/app/src/main/kotlin/com/dailytracker/daily_tracker/HomeBoxActivity.kt',
    ).readAsStringSync();
    expect(box, contains('WindowManager.LayoutParams.FLAG_SECURE'));
    expect(box, contains('HomeDay.isLocked(this)'));
    final onNewIntent = box
        .split('override fun onNewIntent(')
        .last
        .split('\n  private fun ')
        .first;
    expect(onNewIntent, isNot(contains('startActivity(')));
    expect(onNewIntent, contains('invokeMethod("open"'));
  });

  test('HomeListReceiver enforces App Lock and action validation before launching HomeBoxActivity', () {
    final list = File(
      'android/app/src/main/kotlin/com/dailytracker/daily_tracker/HomeList.kt',
    ).readAsStringSync();
    final receiver = list.split('class HomeListReceiver').last;
    expect(receiver, contains('intent.action'));
    expect(receiver, contains('HomeDay.isLocked(app)'));
  });

  test('only the notification permission is asked for, not exact alarms', () {
    expect(manifest, contains('android.permission.POST_NOTIFICATIONS'));
    expect(manifest, isNot(contains('SCHEDULE_EXACT_ALARM')));
  });

  test('access to the user\'s photos, music and videos is removed from the merged manifest', () {
    for (final permission in [
      'READ_EXTERNAL_STORAGE',
      'READ_MEDIA_IMAGES',
      'READ_MEDIA_VIDEO',
      'READ_MEDIA_AUDIO',
    ]) {
      expect(
        RegExp('android\\.permission\\.$permission"\\s+tools:node="remove"')
            .hasMatch(manifest),
        isTrue,
        reason: permission,
      );
    }
  });

  group('Android backup rules', () {
    final cloud = File('android/app/src/main/res/xml/data_extraction_rules.xml')
        .readAsStringSync()
        .split('<device-transfer>')
        .first;
    final old = File('android/app/src/main/res/xml/backup_rules.xml')
        .readAsStringSync();

    test('the cloud copy holds the database and nothing else', () {
      expect(cloud, contains('domain="database"'));
      expect(cloud, isNot(contains('sharedpref')));
      expect(cloud, isNot(contains('domain="file"')));
    });

    test('so does the automatic backup of Android 11 and older', () {
      expect(old, contains('domain="database"'));
      expect(old, isNot(contains('sharedpref')));
    });
  });

  test('MainActivity is a FragmentActivity so fingerprint unlock can open its dialog', () {
    final activity = File(
      'android/app/src/main/kotlin/com/dailytracker/daily_tracker/MainActivity.kt',
    ).readAsStringSync();
    expect(
      activity,
      contains('import io.flutter.embedding.android.FlutterFragmentActivity'),
    );
    expect(activity, contains('class MainActivity: FlutterFragmentActivity()'));
  });
}
