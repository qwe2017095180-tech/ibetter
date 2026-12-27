import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Bundled sound effects played via Android SoundPool when `soundEnabled` is true.
enum AppSound {
  checkIn('checkin'),
  uncheck('uncheck'),
  perfectDay('perfect_day'),
  achievement('achievement');

  const AppSound(this.wireName);

  final String wireName;
}

class NotificationHealthStatus {
  const NotificationHealthStatus({
    this.available = true,
    this.notificationsEnabled = false,
    this.agendaChannelEnabled = true,
    this.agendaChannelHighPriority = true,
    this.agendaChannelSilent = false,
    this.habitChannelEnabled = true,
    this.habitChannelHighPriority = true,
    this.habitChannelSilent = false,
    this.exactAlarmAllowed = false,
    this.ignoringBatteryOptimizations = false,
    this.realtimeServiceRunning = false,
    this.realtimeServiceStale = false,
    this.lastBackgroundPollAt = 0,
    this.lastBackgroundSuccessAt = 0,
    this.lastBackgroundError = '',
    this.manufacturer = '',
    this.sdkInt = 0,
  });

  final bool available;
  final bool notificationsEnabled;
  final bool agendaChannelEnabled;
  final bool agendaChannelHighPriority;
  final bool agendaChannelSilent;
  final bool habitChannelEnabled;
  final bool habitChannelHighPriority;
  final bool habitChannelSilent;
  final bool exactAlarmAllowed;
  final bool ignoringBatteryOptimizations;
  final bool realtimeServiceRunning;
  final bool realtimeServiceStale;
  final int lastBackgroundPollAt;
  final int lastBackgroundSuccessAt;
  final String lastBackgroundError;
  final String manufacturer;
  final int sdkInt;

  bool get agendaReady => agendaChannelEnabled && agendaChannelHighPriority && !agendaChannelSilent;
  bool get habitReady => habitChannelEnabled && habitChannelHighPriority && !habitChannelSilent;
  bool get realtimeReady => realtimeServiceRunning && !realtimeServiceStale;

  factory NotificationHealthStatus.fromMap(Map<Object?, Object?> data) {
    int number(String key) => data[key] is num ? (data[key] as num).toInt() : 0;
    return NotificationHealthStatus(
      notificationsEnabled: data['notificationsEnabled'] == true,
      agendaChannelEnabled: data['agendaChannelEnabled'] != false,
      agendaChannelHighPriority: data['agendaChannelHighPriority'] != false,
      agendaChannelSilent: data['agendaChannelSilent'] == true,
      habitChannelEnabled: data['habitChannelEnabled'] != false,
      habitChannelHighPriority: data['habitChannelHighPriority'] != false,
      habitChannelSilent: data['habitChannelSilent'] == true,
      exactAlarmAllowed: data['exactAlarmAllowed'] == true,
      ignoringBatteryOptimizations: data['ignoringBatteryOptimizations'] == true,
      realtimeServiceRunning: data['realtimeServiceRunning'] == true,
      realtimeServiceStale: data['realtimeServiceStale'] == true,
      lastBackgroundPollAt: number('lastBackgroundPollAt'),
      lastBackgroundSuccessAt: number('lastBackgroundSuccessAt'),
      lastBackgroundError: data['lastBackgroundError']?.toString() ?? '',
      manufacturer: data['manufacturer']?.toString() ?? '',
      sdkInt: number('sdkInt'),
    );
  }
}

class NativeTestAlarmResult {
  const NativeTestAlarmResult({this.ok = false, this.exact = false, this.triggerAt = 0});

  final bool ok;
  final bool exact;
  final int triggerAt;
}

/// Platform bridge for Android gallery image picking, native SoundPool SFX, & home-screen widget sync.
class NativeBridge {
  const NativeBridge();

  static const _channel = MethodChannel('com.ibetter.clone.ibetter/native_bridge');

  bool get _isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<T?> _invoke<T>(String method, [Map<String, dynamic>? arguments]) async {
    if (!_isAndroid || !Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } catch (_) {
      return null;
    }
  }

  Future<String?> scanQrCode() => _invoke<String>('scanQrCode');

  Future<void> configureQingsongBackground(Map<String, dynamic> settings) async {
    await _invoke<void>('configureQingsongBackground', settings);
  }

  Future<void> syncNativeDeadlineState({
    required bool enabled,
    required List<int> reminderMinutes,
    required Map<String, String> scheduledDeadlines,
    List<String> locallyOverriddenIds = const [],
  }) async {
    await _invoke<void>('syncNativeDeadlineState', {
      'deadlineReminderEnabled': enabled,
      'deadlineReminderMinutes': reminderMinutes,
      'dartScheduledDeadlines': scheduledDeadlines,
      'locallyOverriddenIds': locallyOverriddenIds,
    });
  }

  Future<void> triggerQingsongBackgroundPoll() async {
    await _invoke<void>('triggerQingsongBackgroundPoll');
  }

  Future<Map<String, dynamic>?> readBackgroundNoticesCache() async {
    try {
      final raw = await _invoke<String>('readBackgroundNoticesCache');
      return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<bool> claimQingsongPush(String id, String secret) async =>
      await _invoke<bool>('claimQingsongPush', {'id': id, 'relaySecret': secret}) ?? true;

  Future<NotificationHealthStatus> getNotificationHealth() async {
    final data = await _invoke<Map<Object?, Object?>>('getNotificationHealth');
    return data == null
        ? const NotificationHealthStatus(available: false)
        : NotificationHealthStatus.fromMap(data);
  }

  Future<bool> openNotificationSettings({String? channelId}) async =>
      await _invoke<bool>('openNotificationSettings', {'channelId': channelId}) ?? false;

  Future<bool> openExactAlarmSettings() async =>
      await _invoke<bool>('openExactAlarmSettings') ?? false;

  Future<bool> openAutoStartSettings() async =>
      await _invoke<bool>('openAutoStartSettings') ?? false;

  Future<NativeTestAlarmResult> scheduleNativeTestAlarm({int delaySeconds = 15}) async {
    final data = await _invoke<Map<Object?, Object?>>('scheduleNativeTestAlarm', {
      'delaySeconds': delaySeconds,
    });
    return NativeTestAlarmResult(
      ok: data?['ok'] == true,
      exact: data?['exact'] == true,
      triggerAt: data?['triggerAt'] is num ? (data!['triggerAt'] as num).toInt() : 0,
    );
  }

  Future<bool> isIgnoringBatteryOptimizations() async =>
      await _invoke<bool>('isIgnoringBatteryOptimizations') ?? false;
  Future<bool> openBatteryOptimizationSettings() async =>
      await _invoke<bool>('openBatteryOptimizationSettings') ?? false;
  Future<bool> consumeQingsongTab() async => await _invoke<bool>('consumeQingsongTab') ?? false;
  Future<void> refreshQingsongWidget() async {
    await _invoke<void>('refreshQingsongWidget');
  }

  /// Whether the current runtime supports picking custom photos directly from a gallery.
  bool get supportsGalleryPicker => _isAndroid;

  /// Opens the Android system photo picker for [slot] (`avatar` or `cover`),
  /// copies the selected file into app-private storage, and returns its path.
  Future<String?> pickImage(String slot) async {
    if (!_isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('pickImage', {'slot': slot});
    } catch (e) {
      debugPrint('NativeBridge.pickImage failed: $e');
      return null;
    }
  }

  /// Plays a bundled short feedback sound on Android (`SoundPool`).
  Future<void> playSound(AppSound sound) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('playSound', {'type': sound.wireName});
    } catch (e) {
      debugPrint('NativeBridge.playSound failed: $e');
    }
  }

  /// Pushes today's habit summary to the Android home-screen AppWidget.
  Future<void> updateHomeWidget({
    required String title,
    required List<String> lines,
    required int doneCount,
    required int totalCount,
  }) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('updateHomeWidget', {
        'title': title,
        'lines': lines,
        'doneCount': doneCount,
        'totalCount': totalCount,
      });
    } catch (e) {
      debugPrint('NativeBridge.updateHomeWidget failed: $e');
    }
  }
}

final nativeBridgeProvider = Provider<NativeBridge>((ref) => const NativeBridge());

final notificationHealthProvider = FutureProvider.autoDispose<NotificationHealthStatus>((ref) {
  final lifecycle = AppLifecycleListener(onResume: () => ref.invalidateSelf());
  ref.onDispose(lifecycle.dispose);
  return ref.watch(nativeBridgeProvider).getNotificationHealth();
});
