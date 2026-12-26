import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'app/app.dart';
import 'core/platform/native_bridge.dart';
import 'core/providers.dart';
import 'features/qingsong/qingsong_providers.dart';
import 'features/reminders/notification_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeDateFormatting('zh_CN');
  final container = ProviderContainer();
  // Best effort: notification init must never block app start.
  try {
    final notifications = container.read(notificationServiceProvider);
    await notifications.init();
    unawaited(_resyncReminders(container, notifications));
  } catch (e, st) {
    debugPrint('Notification init failed: $e\n$st');
  }
  runApp(UncontrolledProviderScope(container: container, child: const IBetterApp()));
}

Future<void> _resyncReminders(
  ProviderContainer container,
  NotificationService notifications,
) async {
  try {
    final habits = await container.read(habitRepositoryProvider).watchAll().first;
    final reminders = await container.read(reminderRepositoryProvider).getAll();
    await notifications.resyncAll(habits, reminders);
    final prefs = await container.read(appPrefsStoreProvider).load();
    await notifications.syncReportReminder(
      enabled: prefs.reportReminderEnabled,
      minutesOfDay: prefs.reportReminderMinutes,
    );
    final qsConfig = await container.read(qingsongConfigStoreProvider).load();
    final cachedNotices = await container.read(qingsongNoticeCacheStoreProvider).load();
    await notifications.syncQingsongDeadlines(
      cachedNotices,
      enabled: qsConfig.deadlineReminderEnabled,
      reminderMinutes: qsConfig.deadlineReminderMinutes,
    );
    await container.read(nativeBridgeProvider).syncNativeDeadlineState(
      enabled: qsConfig.deadlineReminderEnabled,
      reminderMinutes: qsConfig.deadlineReminderMinutes,
      scheduledDeadlines: activeDeadlineMap(
        cachedNotices,
        enabled: qsConfig.deadlineReminderEnabled,
      ),
    );
  } catch (e, st) {
    debugPrint('Notification resync failed: $e\n$st');
  }
}
