// Keeps the bridge alive while the app is in the background.
//
// Android: a small native foreground service (see android/.../BridgeService.kt)
// shows a persistent notification, which stops the system from killing the
// process. The Flutter engine is cached in the Application object, so the
// Dart bridge keeps running even when the screen is off or the app is swiped
// away from recents.
//
// iOS: there is no foreground service. The app declares the
// "bluetooth-central" background mode, so iOS keeps delivering BLE events to
// the app while it is in the background. iOS still ends the app if the user
// force-quits it, and may end it under memory pressure.

import 'dart:io';

import 'package:flutter/services.dart';

class BackgroundService {
  // Service control lives on the Application-level channel (works with no
  // activity open); permission and settings screens need the activity.
  static const _channel = MethodChannel('org.meshbridge/keepalive');
  static const _activity = MethodChannel('org.meshbridge/activity');

  /// Invoked when the user taps "Stop" in the Android notification.
  static void setStopHandler(void Function() onStop) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopRequested') onStop();
      return null;
    });
  }

  static Future<void> start(String text) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<void>('start', {'text': text});
  }

  static Future<void> update(String text) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<void>('update', {'text': text});
  }

  static Future<void> stop() async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<void>('stop');
  }

  /// Asks for the Android 13+ notification permission (needed to see the
  /// persistent notification; the service runs either way).
  static Future<void> requestNotificationPermission() async {
    if (!Platform.isAndroid) return;
    await _activity.invokeMethod<void>('requestNotificationPermission');
  }

  /// Opens the system battery-optimisation list so the user can exempt the
  /// app, which makes background relaying more reliable on some phones.
  static Future<void> openBatterySettings() async {
    if (!Platform.isAndroid) return;
    await _activity.invokeMethod<void>('openBatterySettings');
  }
}
