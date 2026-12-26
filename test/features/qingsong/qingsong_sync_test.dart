import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ibetter/core/platform/native_bridge.dart';
import 'package:ibetter/core/providers.dart';
import 'package:ibetter/features/qingsong/qingsong_config.dart';
import 'package:ibetter/features/qingsong/qingsong_providers.dart';
import 'package:ibetter/features/qingsong/qingsong_relay_client.dart';
import 'package:ibetter/features/qingsong/qingsong_notice_cache.dart';
import 'package:ibetter/features/reminders/notification_service.dart';
import 'package:ibetter/core/db/app_database.dart';
import 'package:ibetter/data/repositories/drift_agenda_repository.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/features/qingsong/qingsong_client.dart';
import 'package:ibetter/features/qingsong/qingsong_sync_service.dart';

class _CacheBridge extends NativeBridge {
  final claimedIds = <String>[];
  Map<String, String> lastNativeDeadlines = const {};

  @override
  Future<Map<String, dynamic>?> readBackgroundNoticesCache() async => {
    'updatedAt': 101,
    'lastEventId': 'native',
    'notifiedPushIds': ['already'],
    'notices': [
      {'id': 'x', 'title': '后台日程', 'deadline': '2026-12-20'},
    ],
  };

  @override
  Future<bool> claimQingsongPush(String id, String secret) async {
    if (claimedIds.contains(id)) return false;
    claimedIds.add(id);
    return true;
  }

  @override
  Future<void> syncNativeDeadlineState({
    required bool enabled,
    required List<int> reminderMinutes,
    required Map<String, String> scheduledDeadlines,
  }) async {
    lastNativeDeadlines = Map.of(scheduledDeadlines);
  }
}

class _Notifications extends NoopNotificationService {
  final alerts = <String>[];
  final planned = <String>[];
  @override
  Future<void> syncQingsongDeadlines(
    List<QingsongNotice> notices, {
    required bool enabled,
    required List<int> reminderMinutes,
  }) async {
    planned.addAll(notices.map((n) => n.id));
  }

  @override
  Future<void> showQingsongPushNotification({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) async {
    alerts.add(title);
  }
}

class _FakeQingsongApi implements QingsongApi {
  final List<QingsongNotice> remoteNotices = [];
  final List<({String id, bool done})> statusCalls = [];
  final List<String> updatedIds = [];
  final List<String> deletedIds = [];
  int _seq = 0;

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
    updatedIds.add(remoteId);
    final idx = remoteNotices.indexWhere((n) => n.id == remoteId);
    if (idx < 0) throw const QingsongException('not found', statusCode: 404);
    final old = remoteNotices[idx];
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
    remoteNotices[idx] = next;
    return next;
  }

  @override
  Future<void> deleteNotice(String remoteId) async {
    deletedIds.add(remoteId);
    remoteNotices.removeWhere((n) => n.id == remoteId);
  }

  @override
  Future<QingsongPing> ping() async => const QingsongPing(version: '1.1.1', protocol: 1);

  @override
  Future<List<QingsongNotice>> fetchNotices() async => List.of(remoteNotices);

  @override
  Future<Map<String, String>> createItems(List<AgendaItem> items) async {
    final map = <String, String>{};
    for (final it in items) {
      final id = 'qs-${++_seq}';
      map[it.clientId] = id;
      remoteNotices.add(
        QingsongNotice(
          id: id,
          title: it.title,
          summary: it.note,
          deadline: it.timeLabel != null ? '${it.date} ${it.timeLabel}' : it.date,
          status: 'todo',
          group: 'iBetter',
          externalId: it.clientId,
        ),
      );
    }
    return map;
  }

  @override
  Future<void> setStatus(String remoteId, {required bool done}) async {
    statusCalls.add((id: remoteId, done: done));
    final idx = remoteNotices.indexWhere((n) => n.id == remoteId);
    if (idx < 0) throw const QingsongException('not found', statusCode: 404);
    final old = remoteNotices[idx];
    remoteNotices[idx] = QingsongNotice(
      id: old.id,
      title: old.title,
      summary: old.summary,
      deadline: old.deadline,
      status: done ? 'done' : 'todo',
      group: old.group,
      externalId: old.externalId,
    );
  }

  @override
  Future<QingsongNotice?> setNoticeStatus(String remoteId, String status) async {
    final idx = remoteNotices.indexWhere((n) => n.id == remoteId);
    if (idx < 0) throw const QingsongException('not found', statusCode: 404);
    final updated = remoteNotices[idx].copyWith(status: status);
    remoteNotices[idx] = updated;
    return updated;
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('normalizeQingsongAddress handles bare IP, host:port, and full URL', () {
    expect(normalizeQingsongAddress('192.168.1.8').toString(), 'http://192.168.1.8:7790');
    expect(normalizeQingsongAddress('192.168.1.8:8000').toString(), 'http://192.168.1.8:8000');
    expect(normalizeQingsongAddress('http://10.0.0.2:7790/').toString(), 'http://10.0.0.2:7790');
    expect(normalizeQingsongAddress('   '), isNull);
    expect(normalizeQingsongAddress('ftp://192.168.1.8'), isNull);
  });

  group('QingsongSyncService', () {
    late AppDatabase db;
    late DriftAgendaRepository repo;
    late _FakeQingsongApi api;
    late QingsongSyncService service;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      repo = DriftAgendaRepository(db);
      api = _FakeQingsongApi();
      service = QingsongSyncService(api: api, repository: repo);
    });

    tearDown(() => db.close());

    test('merges native snapshots and deduplicates foreground alerts', () async {
      const config = QingsongConfig(relaySecret: 'QingsongTestVectorSecret20261217');
      final notifications = _Notifications();
      final bridge = _CacheBridge();
      final cache = MemoryQingsongNoticeCacheStore();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          nativeBridgeProvider.overrideWithValue(bridge),
          notificationServiceProvider.overrideWithValue(notifications),
          qingsongConfigStoreProvider.overrideWithValue(InMemoryQingsongConfigStore(config)),
          qingsongNoticeCacheStoreProvider.overrideWithValue(cache),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(qingsongSyncProvider.notifier);
      await controller.importBackground();
      expect((await repo.getAll()).single.title, '后台日程');
      expect((await container.read(qingsongNoticesProvider.future)).single.id, 'x');
      expect(notifications.planned, ['x']);
      expect(bridge.lastNativeDeadlines, {'x': '2026-12-20'});
      const snapshot = RelaySnapshot(
        notices: [QingsongNotice(id: 'x', title: '最新日程', deadline: '2026-12-20')],
        serverTime: 102,
        lastEventId: 'new',
        pushAlerts: [
          QingsongPushAlert('already', '已通知', '', null),
          QingsongPushAlert('next', '汇总', '', 'x'),
        ],
      );
      await controller.receive(snapshot, config);
      await controller.receive(snapshot, config);
      await controller.importBackground();
      expect(notifications.alerts, ['汇总']);
      expect((await cache.load()).single.title, '最新日程');
      expect((await repo.getAll()).single.title, '最新日程');
      final saved = await container.read(qingsongConfigProvider.future);
      expect(saved.lastRelayEventId, 'new');
      expect(saved.notifiedPushIds, containsAll(['already', 'next']));
      await container
          .read(qingsongConfigProvider.notifier)
          .change((c) => c.copyWith(connectionMode: 'lan'));
      await controller.receive(const RelaySnapshot(notices: [], serverTime: 103), config);
      expect((await repo.getAll()).single.title, '最新日程');
    });

    test('suppresses stale catch-up backlog alerts and coalesces bursts on app open', () async {
      final now = DateTime(2026, 12, 26, 21, 0);
      final nowMs = now.millisecondsSinceEpoch;
      const config = QingsongConfig(relaySecret: 'QingsongTestVectorSecret20261217');
      final notifications = _Notifications();
      final bridge = _CacheBridge();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          nowProvider.overrideWithValue(() => now),
          nativeBridgeProvider.overrideWithValue(bridge),
          notificationServiceProvider.overrideWithValue(notifications),
          qingsongConfigStoreProvider.overrideWithValue(InMemoryQingsongConfigStore(config)),
          qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(qingsongSyncProvider.notifier);

      // Historical backlog (3h ago & 1h ago) must be silently claimed without popping notifications.
      await controller.receive(
        RelaySnapshot(
          notices: const [QingsongNotice(id: 'n1', title: '作业', deadline: '2026-12-27')],
          serverTime: nowMs - 3600 * 1000,
          lastEventId: 'ev-old',
          fromOfflineMailbox: true,
          pushAlerts: [
            QingsongPushAlert('old-1', '早间汇总', '', null, timestamp: nowMs - 3 * 3600 * 1000),
            QingsongPushAlert('old-2', '午间新日程', '', 'n1', timestamp: nowMs - 3600 * 1000),
          ],
        ),
        config,
        catchUp: true,
      );
      expect(notifications.alerts, isEmpty);
      expect(bridge.claimedIds, ['old-1', 'old-2']);
      final afterOld = await container.read(qingsongConfigProvider.future);
      expect(afterOld.notifiedPushIds, containsAll(['old-1', 'old-2']));

      // Multiple fresh pushes in one batch coalesce to at most the latest 1 popup while claiming all.
      await controller.receive(
        RelaySnapshot(
          notices: const [QingsongNotice(id: 'n1', title: '作业', deadline: '2026-12-27')],
          serverTime: nowMs - 60 * 1000,
          lastEventId: 'ev-fresh',
          fromOfflineMailbox: true,
          pushAlerts: [
            QingsongPushAlert('fresh-1', '新日程 1', '', 'n1', timestamp: nowMs - 2 * 60 * 1000),
            QingsongPushAlert('fresh-2', '新日程 2', '', 'n1', timestamp: nowMs - 60 * 1000),
          ],
        ),
        config,
        catchUp: true,
      );
      expect(notifications.alerts, ['新日程 2']);
      expect(bridge.claimedIds, containsAll(['fresh-1', 'fresh-2']));
    });

    test('pushes new local item, pulls remote notice, and syncs status bidirectionally', () async {
      // Seed one remote notice on PC and one local agenda on phone.
      api.remoteNotices.add(
        const QingsongNotice(
          id: 'pc-1',
          title: '交设计表达作业',
          summary: 'A3 五视图',
          category: '作业',
          deadline: '2026-11-25 16:00',
          status: 'new',
          group: '设计班群',
        ),
      );

      final localId = await repo.create(
        const AgendaDraft(
          date: '2026-11-25',
          minutesOfDay: 18 * 60 + 30,
          title: '去图书馆还书',
          note: '三本专业书',
          syncToRemote: true,
        ),
      );

      // First sync: uploads local item + pulls pc-1.
      final r1 = await service.sync();
      expect(r1.uploaded, 1);
      expect(r1.inserted, 1);

      final todayItems = await repo.watchByDate('2026-11-25').first;
      expect(todayItems.length, 2);
      final pcItem = todayItems.singleWhere((e) => e.remoteId == 'pc-1');
      final syncedLocal = todayItems.singleWhere((e) => e.id == localId);
      expect(syncedLocal.remoteId, isNotNull);

      // User completes pc-1 on phone -> next sync pushes done to PC.
      await repo.setDone(pcItem.id, true);
      final r2 = await service.sync();
      expect(r2.statusPushed, 1);
      expect(api.remoteNotices.singleWhere((n) => n.id == 'pc-1').status, 'done');

      // PC marks local item done -> next sync updates phone.
      await api.setStatus(syncedLocal.remoteId!, done: true);
      final r3 = await service.sync();
      expect(r3.updated, 1);
      expect((await repo.getById(localId))!.isDone, isTrue);

      // Phone edits title, deadline time, category, and >40-char note -> pushes cleanly to PC.
      final longNote = '这是一段超过四十个字符的详细备注内容，用来验证手机修改后电脑保存完整详情且校验不报错。';
      await repo.updateContent(
        localId,
        title: '去图书馆还书（改到晚七点半）',
        date: '2026-11-28',
        minutesOfDay: 19 * 60 + 30,
        note: longNote,
        category: '作业',
      );
      final r4 = await service.sync();
      expect(r4.warnings, isEmpty);
      final syncedRemote = api.remoteNotices.singleWhere((n) => n.id == syncedLocal.remoteId);
      expect(syncedRemote.title, '去图书馆还书（改到晚七点半）');
      expect(syncedRemote.deadline, '2026-11-28 19:30');
      expect(syncedRemote.category, '作业');
      expect(syncedRemote.detail, longNote);
      expect(syncedRemote.summary, longNote.substring(0, 40));
      expect((await repo.getById(localId))!.dirty, isFalse);
    });
  });

  test('QingsongClient communicates over real HTTP and checks Bearer token', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    const expectedToken = 'ABCD2345';
    final stored = <Map<String, dynamic>>[
      {
        'id': 'n1',
        'title': '实验报告',
        'summary': '周五提交',
        'category': '作业',
        'deadline': '2026-11-25 20:00',
        'status': 'todo',
        'group': '课程群',
      },
    ];

    server.listen((req) async {
      final auth = req.headers.value(HttpHeaders.authorizationHeader);
      if (auth != 'Bearer $expectedToken') {
        req.response
          ..statusCode = 401
          ..write(jsonEncode({'ok': false, 'error': '配对码不对'}));
        await req.response.close();
        return;
      }
      final bodyText = await utf8.decoder.bind(req).join();
      final body = bodyText.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(bodyText) as Map<String, dynamic>;

      if (req.uri.path == '/bridge/v1/ping') {
        req.response.write(
          jsonEncode({'ok': true, 'app': 'qingsong-rili', 'version': '1.1.1', 'protocol': 1}),
        );
      } else if (req.uri.path == '/bridge/v1/notices' && req.method == 'GET') {
        req.response.write(jsonEncode({'ok': true, 'notices': stored}));
      } else if (req.uri.path == '/bridge/v1/notices' && req.method == 'POST') {
        final items = body['items'] as List;
        final created = [
          for (final it in items)
            {
              'clientId': (it as Map)['clientId'],
              'id': 'srv-${it['clientId']}',
              'category': it['category'],
            },
        ];
        req.response.write(jsonEncode({'ok': true, 'items': created}));
      } else if (req.uri.path == '/bridge/v1/notices/status') {
        req.response.write(jsonEncode({'ok': true}));
      }
      await req.response.close();
    });

    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final badClient = QingsongClient(baseUri: baseUri, token: 'WRONG');
    expect(
      () => badClient.ping(),
      throwsA(isA<QingsongException>().having((e) => e.statusCode, 'status', 401)),
    );

    final client = QingsongClient(baseUri: baseUri, token: 'abcd2345'); // lowercase auto-uppercased
    final ping = await client.ping();
    expect(ping.version, '1.1.1');
    final notices = await client.fetchNotices();
    expect(notices.single.title, '实验报告');
    final created = await client.createItems(const [
      AgendaItem(id: 1, date: '2026-11-25', title: '买文具', category: '作业', clientId: 'ib-1'),
    ]);
    expect(created['ib-1'], 'srv-ib-1');
    await client.setStatus('n1', done: true);
  });
}
