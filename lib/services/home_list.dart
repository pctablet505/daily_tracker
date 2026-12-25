import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _platform = MethodChannel('daily_tracker/platform');

/// Today's list on the phone's home screen. [unsupported]: the phone is older
/// than Android 12, or its home screen does not let an app offer one.
enum HomeListState { unsupported, absent, placed }

Future<HomeListState> homeListState() async {
  try {
    final name = await _platform.invokeMethod<String>('homeListState');
    return HomeListState.values.asNameMap()[name] ?? HomeListState.unsupported;
  } on MissingPluginException {
    return HomeListState.unsupported;
  } on PlatformException catch (e) {
    debugPrint('Could not ask about the home-screen list: $e');
    return HomeListState.unsupported;
  }
}

/// Shows the phone's own question whether to put the list on the home screen.
Future<void> offerHomeList() async {
  try {
    await _platform.invokeMethod<void>('offerHomeList');
  } on PlatformException catch (e) {
    debugPrint('Could not offer the home-screen list: $e');
  }
}
