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
    // Granting special access does not upgrade the existing inexact alarms.
    // Rebuild them on return from Settings without waiting for a cold start.
    bool? lastExactAccess;
    container.listen(notificationHealthProvider, (_, next) {
      final health = next.asData?.value;
      if (health == null || !health.available) return;
      if (lastExactAccess != null && lastExactAccess != health.exactAlarmAllowed) {
        unawaited(_resyncReminders(container, notifications));
      }
      lastExactAccess = health.exactAlarmAllowed;
    });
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
  } catch (e, st) {
    debugPrint('Notification resync failed: $e\n$st');
  }
  try {
    // Load the PC cache through its provider and merge all local rows, even
    // when a habit or report could not be scheduled.
    await container.read(qingsongNoticesProvider.notifier).resyncDeadlines();
  } catch (e, st) {
    debugPrint('Agenda reminder resync failed: $e\n$st');
  }
}
