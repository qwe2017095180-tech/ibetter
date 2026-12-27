import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/features/reminders/local_notification_service.dart';
import 'package:timezone/timezone.dart' as tz;

import '../reminders/notification_scheduling_test.dart' show FakeNotificationSchedulerAdapter;

void main() {
  test(
    'deadline reminders use local time, exclude archived items and survive habit cleanup',
    () async {
      final adapter = FakeNotificationSchedulerAdapter();
      final service = LocalNotificationService(
        adapter: adapter,
        isSupportedPlatformOverride: true,
        getLocalTimezone: () async => 'Asia/Shanghai',
        nowProvider: () => tz.TZDateTime(tz.local, 2026, 12, 17, 12),
      );
      await service.init();
      adapter.seedPending(const PendingNotificationRequest(107, '', '', 'habit:1'));
      adapter.seedPending(const PendingNotificationRequest(70000000, '', '', 'qingsong:old'));
      await service.syncQingsongDeadlines(
        const [
          QingsongNotice(id: 'a', title: '课', deadline: '2026-12-17 13:00'),
          QingsongNotice(id: 'b', title: '报告', deadline: '2026-12-17'),
          QingsongNotice(id: 'c', title: '过期', deadline: '2026-12-16'),
          QingsongNotice(id: 'd', title: '已完成', deadline: '2026-12-18', status: 'done'),
          QingsongNotice(id: 'e', title: '已忽略', deadline: '2026-12-18', status: 'skip'),
        ],
        enabled: true,
        reminderMinutes: [30, 120],
      );
      expect(adapter.cancelledIds, [70000000]);
      expect(adapter.scheduledCalls.map((c) => c.scheduledDate), [
        tz.TZDateTime(tz.local, 2026, 12, 17, 12, 30),
        tz.TZDateTime(tz.local, 2026, 12, 17, 21, 59),
        tz.TZDateTime(tz.local, 2026, 12, 17, 23, 29),
      ]);
      await service.resyncAll([], []);
      expect(adapter.pending, hasLength(3));
      expect(adapter.pending.keys, everyElement(inInclusiveRange(70000000, 70999999)));
      expect(adapter.scheduledCalls.first.payload, 'qingsong:a');
      expect(
        adapter.scheduledCalls.every(
          (c) => c.androidScheduleMode == AndroidScheduleMode.alarmClock,
        ),
        isTrue,
      );
      final details = adapter.scheduledCalls.first.notificationDetails.android!;
      expect(details.visibility, NotificationVisibility.public);
      expect(details.category, AndroidNotificationCategory.reminder);
      adapter.canScheduleExactResult = false;
      adapter.scheduledCalls.clear();
      await service.syncQingsongDeadlines(
        const [QingsongNotice(id: 'a', title: '课', deadline: '2026-12-17 13:00')],
        enabled: true,
        reminderMinutes: [30],
      );
      expect(
        adapter.scheduledCalls.single.androidScheduleMode,
        AndroidScheduleMode.inexactAllowWhileIdle,
      );
      adapter.canScheduleExactResult = true;
      adapter.attemptedModes.clear();
      adapter.throwPlatformExceptionOnAlarmClock = true;
      adapter.throwPlatformExceptionOnExact = true;
      await service.syncQingsongDeadlines(
        const [QingsongNotice(id: 'a', title: '课', deadline: '2026-12-17 13:00')],
        enabled: true,
        reminderMinutes: [30],
      );
      expect(adapter.attemptedModes, [
        AndroidScheduleMode.alarmClock,
        AndroidScheduleMode.exactAllowWhileIdle,
        AndroidScheduleMode.inexactAllowWhileIdle,
      ]);
      adapter.throwPlatformExceptionOnAlarmClock = false;
      adapter.throwPlatformExceptionOnExact = false;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final many = List.generate(80, (i) => QingsongNotice(id: '$i', title: '任务', deadline: '2026-12-18'));
      await service.syncQingsongDeadlines(
        many,
        enabled: true,
        reminderMinutes: [15],
      );
      expect(adapter.pending, hasLength(60));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await service.syncQingsongDeadlines(many, enabled: true, reminderMinutes: [15]);
      expect(adapter.pending, hasLength(80));
      await service.syncQingsongDeadlines([], enabled: false, reminderMinutes: []);
      expect(adapter.pending, isEmpty);
      await service.showQingsongPushNotification(
        id: 71000001,
        title: '汇总',
        body: '今日',
        payload: 'qingsong:a',
      );
      expect(adapter.shown.single.payload, 'qingsong:a');
    },
  );
}
