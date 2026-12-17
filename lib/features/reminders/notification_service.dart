import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/habit.dart';
import '../../domain/models/qingsong_notice.dart';
import '../../domain/models/reminder.dart';
import 'local_notification_service.dart';

/// ===== Contract (WP8 owns the implementation, keep this public API stable) =====
abstract class NotificationService {
  Future<void> syncQingsongDeadlines(
    List<QingsongNotice> notices, {
    required bool enabled,
    required List<int> reminderMinutes,
  });
  Future<void> showQingsongPushNotification({
    required int id,
    required String title,
    required String body,
    String? payload,
  });

  /// Initialise plugin + timezone. Safe to call once at startup.
  Future<void> init();

  /// Ask OS permission. Returns true if granted.
  Future<bool> requestPermission();

  /// Cancel all of [habit]'s scheduled notifications, then schedule [reminders]
  /// (only if habit.isActive and reminder.enabled).
  Future<void> syncHabit(Habit habit, List<Reminder> reminders);

  /// Cancel every notification of [habitId] (habit paused / deleted).
  Future<void> cancelHabit(int habitId);

  /// Re-sync everything (e.g. app start / timezone change).
  Future<void> resyncAll(List<Habit> habits, List<Reminder> reminders);

  /// Schedule or cancel the weekly report reminder (Sunday at [minutesOfDay]).
  Future<void> syncReportReminder({required bool enabled, required int minutesOfDay});

  /// Fires an immediate test notification (for the notification troubleshooting page).
  Future<bool> showTestNotification();
}

/// STUB no-op — WP8 replaces the provider body with the real implementation.
class NoopNotificationService implements NotificationService {
  @override
  Future<void> syncQingsongDeadlines(
    List<QingsongNotice> notices, {
    required bool enabled,
    required List<int> reminderMinutes,
  }) async {}
  @override
  Future<void> showQingsongPushNotification({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) async {}
  @override
  Future<void> init() async {}
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<void> syncHabit(Habit habit, List<Reminder> reminders) async {}
  @override
  Future<void> cancelHabit(int habitId) async {}
  @override
  Future<void> resyncAll(List<Habit> habits, List<Reminder> reminders) async {}
  @override
  Future<void> syncReportReminder({required bool enabled, required int minutesOfDay}) async {}
  @override
  Future<bool> showTestNotification() async => true;
}

final notificationServiceProvider = Provider<NotificationService>(
  (ref) => LocalNotificationService(),
);
