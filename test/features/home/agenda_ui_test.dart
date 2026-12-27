import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:ibetter/app/router.dart';
import 'package:ibetter/app/theme/app_theme.dart';
import 'package:ibetter/core/db/app_database.dart';
import 'package:ibetter/core/prefs/app_prefs.dart';
import 'package:ibetter/core/providers.dart';
import 'package:ibetter/data/repositories/drift_agenda_repository.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/features/home/home_page.dart';
import 'package:ibetter/features/qingsong/qingsong_client.dart';
import 'package:ibetter/features/qingsong/qingsong_config.dart';
import 'package:ibetter/features/qingsong/qingsong_notice_cache.dart';
import 'package:ibetter/features/qingsong/qingsong_providers.dart';
import 'package:ibetter/features/reminders/notification_service.dart';
import 'package:material_ui/material_ui.dart';

class _AgendaReminders extends NoopNotificationService {
  final plans = <List<QingsongNotice>>[];
  int permissionRequests = 0;

  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    return true;
  }

  @override
  Future<void> syncQingsongDeadlines(
    List<QingsongNotice> notices, {
    required bool enabled,
    required List<int> reminderMinutes,
  }) async {
    plans.add(enabled ? notices : []);
  }
}

class _StubQingsongApi implements QingsongApi {
  final List<QingsongNotice> notices;
  final List<AgendaItem> uploaded = [];
  final List<({String id, bool done})> statusPushed = [];
  final List<Map<String, Object?>> updatedCalls = [];

  _StubQingsongApi(this.notices);

  @override
  Future<QingsongNotice?> updateNotice(
    String remoteId, {
    String? title,
    String? deadline,
    bool clearDeadline = false,
    String? category,
    String? note,
    String? status,
    int? updatedAt,
  }) async {
    updatedCalls.add({
      'id': remoteId,
      'title': title,
      'deadline': deadline,
      'category': category,
      'note': note,
      'status': status,
    });
    final idx = notices.indexWhere((n) => n.id == remoteId);
    if (idx >= 0) {
      final old = notices[idx];
      final detail = note ?? old.detail;
      final summary = note == null ? old.summary : (note.length > 40 ? note.substring(0, 40) : note);
      final next = old.copyWith(
        title: title ?? old.title,
        deadline: clearDeadline ? null : (deadline ?? old.deadline),
        clearDeadline: clearDeadline,
        category: category ?? old.category,
        summary: summary,
        detail: detail,
        status: status ?? old.status,
        updatedAt: updatedAt ?? old.updatedAt,
      );
      notices[idx] = next;
      return next;
    }
    return null;
  }

  @override
  Future<void> deleteNotice(String remoteId) async {
    notices.removeWhere((n) => n.id == remoteId);
  }

  @override
  Future<QingsongPing> ping() async => const QingsongPing(version: '1.1.1', protocol: 1);

  @override
  Future<List<QingsongNotice>> fetchNotices() async => notices;

  @override
  Future<Map<String, String>> createItems(List<AgendaItem> items) async {
    uploaded.addAll(items);
    return {for (final i in items) i.clientId: 'r-${i.clientId}'};
  }

  @override
  Future<void> setStatus(String remoteId, {required bool done}) async {
    statusPushed.add((id: remoteId, done: done));
  }

  @override
  Future<QingsongNotice?> setNoticeStatus(String remoteId, String status) async => null;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  final fixedToday = DateTime(2026, 11, 25);

  late AppDatabase db;
  late DriftAgendaRepository agendaRepo;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    agendaRepo = DriftAgendaRepository(db);
  });

  tearDown(() => db.close());

  Widget buildApp({
    QingsongConfig config = const QingsongConfig(),
    QingsongApi? api,
    NotificationService? notifications,
    AppPrefs prefs = const AppPrefs(),
  }) {
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(path: '/', builder: (_, _) => const HomePage()),
        GoRoute(
          path: Routes.qingsongBoard,
          builder: (_, _) => const Scaffold(body: Text('BOARD_ROUTE')),
        ),
      ],
    );
    return ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        appPrefsStoreProvider.overrideWithValue(MemoryAppPrefsStore(prefs)),
        notificationServiceProvider.overrideWithValue(notifications ?? NoopNotificationService()),
        todayProvider.overrideWithValue(fixedToday),
        nowProvider.overrideWithValue(() => DateTime(2026, 11, 25, 10, 0)),
        qingsongConfigStoreProvider.overrideWithValue(InMemoryQingsongConfigStore(config)),
        qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
        if (api != null) qingsongApiFactoryProvider.overrideWithValue((_, _) => api),
      ],
      child: MaterialApp.router(theme: AppTheme.light(), routerConfig: router),
    );
  }

  Future<void> disposeTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  }

  testWidgets('add today agenda via sheet, toggle done, and delete via long press', (tester) async {
    final reminders = _AgendaReminders();
    await tester.pumpWidget(buildApp(notifications: reminders));
    await tester.pumpAndSettle();

    expect(find.text('即将截止'), findsOneWidget);
    expect(find.byKey(const ValueKey('agenda_empty_prompt')), findsOneWidget);

    // Tap "添加日程" button to open bottom sheet.
    await tester.tap(find.byKey(const ValueKey('add_agenda_button')));
    await tester.pumpAndSettle();

    // Empty title shows validation error.
    await tester.tap(find.byKey(const ValueKey('agenda_submit_button')));
    await tester.pumpAndSettle();
    expect(find.text('请输入日程标题'), findsOneWidget);

    // Fill title + note and submit.
    await tester.enterText(find.byKey(const ValueKey('agenda_title_input')), '交高数作业');
    await tester.enterText(find.byKey(const ValueKey('agenda_note_input')), '课前交到讲台');
    await tester.tap(find.byKey(const ValueKey('agenda_submit_button')));
    await tester.pumpAndSettle();

    expect(find.text('交高数作业'), findsOneWidget);
    // Home card hides gray note summary by default; detail sheet still shows full note.
    expect(find.text('课前交到讲台'), findsNothing);
    expect(find.text('待办 1'), findsOneWidget);

    final saved = await tester.runAsync(() => agendaRepo.watchByDate('2026-11-25').first);
    final id = saved!.single.id;
    expect(reminders.permissionRequests, 1);
    expect(reminders.plans.single.single.id, 'local:$id');
    expect(reminders.plans.single.single.deadline, '2026-11-25');

    // Open detail sheet, verify note is visible there, then edit title and category.
    await tester.tap(find.byKey(ValueKey('agenda_tile_$id')));
    await tester.pumpAndSettle();
    expect(find.text('课前交到讲台'), findsOneWidget);
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('agenda_title_input')), '交线代作业');
    await tester.tap(find.text('作业'));
    await tester.tap(find.byKey(const ValueKey('agenda_submit_button')));
    await tester.pumpAndSettle();
    expect(find.text('交线代作业'), findsOneWidget);
    expect(reminders.plans.last.single.title, '交线代作业');

    // Toggle done checkbox.
    await tester.tap(find.byKey(ValueKey('agenda_checkbox_$id')));
    await tester.pumpAndSettle();
    expect(find.text('近期日程已全部完成，点此查看全部或添加'), findsOneWidget);

    // Re-open all-done item isn't shown on top-3 card; verify DB marks it done.
    final updated = await tester.runAsync(() => agendaRepo.getById(id));
    expect(updated?.isDone, isTrue);
    expect(updated?.title, '交线代作业');
    expect(updated?.category, '作业');
    expect(reminders.plans.last, isEmpty);

    final container = ProviderScope.containerOf(tester.element(find.byType(HomePage)), listen: false);
    final notices = container.read(qingsongNoticesProvider.notifier);
    final local = reminders.plans.first.single;
    await notices.updateNoticeStatus(local, 'todo');
    await tester.pumpAndSettle();
    expect(reminders.plans.last.single.id, local.id);
    await notices.updateNoticeStatus(local, 'done');
    await tester.pumpAndSettle();
    expect(reminders.plans.last, isEmpty);
    await notices.updateNoticeStatus(local, 'todo');
    await tester.pumpAndSettle();
    expect(reminders.plans.last.single.id, local.id);
    await tester.longPress(find.byKey(ValueKey('agenda_tile_$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(reminders.plans.last, isEmpty);
    expect(await tester.runAsync(() => agendaRepo.getById(id)), isNull);
    expect(reminders.permissionRequests, 1);

    await disposeTree(tester);
  });

  testWidgets('auto-syncs from Qingsong on Home open and displays top-3 shortest DDL cards', (tester) async {
    final stubApi = _StubQingsongApi([
      const QingsongNotice(
        id: 'qs-99',
        title: '校运会志愿者培训',
        summary: '晚上 7 点教学楼 302',
        category: '志愿',
        deadline: '2026-11-25 19:00',
        status: 'todo',
        group: '设计学院通知群',
      ),
      const QingsongNotice(
        id: 'qs-100',
        title: '后天作业提交',
        category: '作业',
        deadline: '2026-11-27 18:00',
        status: 'todo',
        group: '班群',
      ),
      const QingsongNotice(
        id: 'qs-101',
        title: '明天社团面试',
        category: '活动',
        deadline: '2026-11-26 10:00',
        status: 'todo',
        group: '社团群',
      ),
      const QingsongNotice(
        id: 'qs-102',
        title: '下周报告',
        category: '作业',
        deadline: '2026-12-02 20:00',
        status: 'todo',
        group: '班群',
      ),
    ]);

    await tester.pumpWidget(
      buildApp(
        config: const QingsongConfig(
          address: '192.168.1.8:7790',
          token: 'ABCD2345',
          autoSync: true,
        ),
        api: stubApi,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('校运会志愿者培训'), findsOneWidget);
    expect(find.text('明天社团面试'), findsOneWidget);
    expect(find.text('后天作业提交'), findsOneWidget);
    expect(find.text('下周报告'), findsNothing);
    expect(find.text('还有 1 条待办 · 查看全部 ›'), findsNothing);
    expect(find.text('晚上 7 点教学楼 302'), findsNothing);
    expect(find.text('今天 19:00'), findsOneWidget);
    expect(find.text('设计学院通知群'), findsOneWidget);

    // Checking it done pushes status back to Qingsong.
    final item = (await tester.runAsync(() => agendaRepo.watchByDate('2026-11-25').first))!.single;
    await tester.tap(find.byKey(ValueKey('agenda_checkbox_${item.id}')));
    await tester.pumpAndSettle();

    expect(stubApi.statusPushed.length + stubApi.updatedCalls.length, greaterThanOrEqualTo(1));
    final pushedId = stubApi.statusPushed.isNotEmpty
        ? stubApi.statusPushed.single.id
        : stubApi.updatedCalls.single['id'];
    expect(pushedId, 'qs-99');

    // Tapping "全部日程" opens the full board route.
    await tester.tap(find.byKey(const ValueKey('home_all_agenda_button')));
    await tester.pumpAndSettle();
    expect(find.text('BOARD_ROUTE'), findsOneWidget);

    await disposeTree(tester);
  });

  testWidgets('shows home agenda note when showAgendaNoteOnHome preference is enabled', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await agendaRepo.create(
        const AgendaDraft(
          date: '2026-11-25',
          title: '提交实验报告',
          note: '带纸质版到 302 教室',
        ),
      );
    });

    await tester.pumpWidget(buildApp(prefs: const AppPrefs(showAgendaNoteOnHome: true)));
    await tester.pumpAndSettle();

    expect(find.text('提交实验报告'), findsOneWidget);
    expect(find.text('带纸质版到 302 教室'), findsOneWidget);

    await disposeTree(tester);
  });
}
