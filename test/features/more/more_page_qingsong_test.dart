import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/app/theme/app_theme.dart';
import 'package:ibetter/core/db/app_database.dart';
import 'package:ibetter/core/platform/native_bridge.dart';
import 'package:ibetter/core/providers.dart';
import 'package:ibetter/data/repositories/drift_agenda_repository.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/features/more/more_page.dart';
import 'package:ibetter/features/qingsong/qingsong_client.dart';
import 'package:ibetter/features/qingsong/qingsong_config.dart';
import 'package:ibetter/features/qingsong/qingsong_notice_cache.dart';
import 'package:ibetter/features/qingsong/qingsong_providers.dart';
import 'package:ibetter/features/reminders/notification_service.dart';
import 'package:material_ui/material_ui.dart';

class _FakeScanBridge extends NativeBridge {
  _FakeScanBridge(this.scanned);
  String? scanned;

  @override
  Future<String?> scanQrCode() async => scanned;
}

class _FakeApi implements QingsongApi {
  @override
  Future<QingsongNotice?> updateNotice(String remoteId,{String? title, String? deadline, bool clearDeadline=false, String? category, String? note, String? status, int? updatedAt}) => throw UnimplementedError();
  @override
  Future<void> deleteNotice(String remoteId)=> throw UnimplementedError();

  @override
  Future<QingsongPing> ping() async => const QingsongPing(version: '1.1.1', protocol: 1);

  @override
  Future<List<QingsongNotice>> fetchNotices() async => const [
    QingsongNotice(
      id: 'n-more-1',
      title: '英语四级报名截止',
      deadline: '2026-11-25 17:00',
      status: 'todo',
      category: '通知',
    ),
  ];

  @override
  Future<Map<String, String>> createItems(List<AgendaItem> items) async => const {};

  @override
  Future<void> setStatus(String remoteId, {required bool done}) async {}

  @override
  Future<QingsongNotice?> setNoticeStatus(String remoteId, String status) async => null;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets('clipboard pairing saves both transports, synchronizes and edits reminders', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const secret = 'QingsongTestVectorSecret20261217';
    final store = InMemoryQingsongConfigStore();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return {'text': 'qingsong://pair?v=2&s=$secret&t=abcd1234&lan=192.168.1.8%3A7790'};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          notificationServiceProvider.overrideWithValue(NoopNotificationService()),
          qingsongConfigStoreProvider.overrideWithValue(store),
          qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
          qingsongApiFactoryProvider.overrideWithValue((_, _) => _FakeApi()),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const MorePage()),
      ),
    );
    await tester.pumpAndSettle();
    final pair = find.text('粘贴口令配对');
    await tester.scrollUntilVisible(pair, 200);
    await tester.pumpAndSettle();
    await tester.tap(pair);
    await tester.pumpAndSettle();
    final paired = await store.load();
    expect(paired.relaySecret, secret);
    expect(paired.token, 'ABCD1234');
    expect(paired.lastTransport, '局域网直连');
    expect(paired.lastSyncAt, isNotNull);
    expect(find.text(secret), findsNothing);
    final row = find.text('截止前本地提醒');
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.text('15 分钟'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((await store.load()).deadlineReminderMinutes, [15, 30, 120, 1440]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });

  testWidgets('MorePage configures Qingsong address/token, tests connection, and syncs', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final configStore = InMemoryQingsongConfigStore();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          notificationServiceProvider.overrideWithValue(NoopNotificationService()),
          qingsongConfigStoreProvider.overrideWithValue(configStore),
          qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
          qingsongApiFactoryProvider.overrideWithValue((_, _) => _FakeApi()),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const MorePage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('粘贴口令配对'), findsOneWidget);
    final manual = find.byKey(const ValueKey('qingsong_manual'));
    await tester.scrollUntilVisible(manual, 200);
    await tester.ensureVisible(manual);
    await tester.pumpAndSettle();
    await tester.tap(manual);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('more_qingsong_address_row')), 200);
    await tester.ensureVisible(find.byKey(const ValueKey('more_qingsong_address_row')));
    await tester.pumpAndSettle();

    // Set address.
    await tester.tap(find.byKey(const ValueKey('more_qingsong_address_row')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('qingsong_address_input')),
      '192.168.1.9:7790',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('192.168.1.9:7790'), findsOneWidget);

    // Set token.
    await tester.ensureVisible(find.byKey(const ValueKey('more_qingsong_token_row')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('more_qingsong_token_row')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('qingsong_token_input')), 'abcd2345');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('ABCD2345'), findsOneWidget);

    // Test connection.
    await tester.ensureVisible(find.byKey(const ValueKey('more_qingsong_test_row')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('more_qingsong_test_row')));
    await tester.pumpAndSettle();
    expect(find.text('已连上轻松日程 v1.1.1'), findsOneWidget);

    // Sync now -> pulls notice into DB.
    final syncRow = find.byKey(const ValueKey('more_qingsong_sync_row'));
    await tester.scrollUntilVisible(syncRow, -200);
    await tester.ensureVisible(syncRow);
    await tester.pumpAndSettle();
    await tester.tap(syncRow);
    await tester.pumpAndSettle();
    expect(find.textContaining('新增 1 条'), findsWidgets);

    final items = await tester.runAsync(
      () => DriftAgendaRepository(db).watchByDate('2026-11-25').first,
    );
    expect(items!.single.title, '英语四级报名截止');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });

  testWidgets('Android QR scan button pairs from scanner output and handles cancel', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const secret = 'QingsongTestVectorSecret20261217';
    final store = InMemoryQingsongConfigStore();
    final bridge = _FakeScanBridge(null);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          nativeBridgeProvider.overrideWithValue(bridge),
          notificationServiceProvider.overrideWithValue(NoopNotificationService()),
          qingsongConfigStoreProvider.overrideWithValue(store),
          qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
          qingsongApiFactoryProvider.overrideWithValue((_, _) => _FakeApi()),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const MorePage()),
      ),
    );
    await tester.pumpAndSettle();

    final scanBtn = find.text('扫码配对');
    expect(scanBtn, findsOneWidget);

    // Cancel returns null without configuring.
    await tester.tap(scanBtn);
    await tester.pumpAndSettle();
    expect((await store.load()).isConfigured, isFalse);

    // Valid QR URI pairs and syncs immediately.
    bridge.scanned = 'qingsong://pair?v=2&s=$secret&t=abcd1234&lan=192.168.1.8%3A7790';
    await tester.tap(scanBtn);
    await tester.pumpAndSettle();
    final paired = await store.load();
    expect(paired.relaySecret, secret);
    expect(paired.token, 'ABCD1234');
    expect(paired.lastSyncAt, isNotNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });

  testWidgets('supports 1 to 7 day deadline reminder selections and persists through JSON', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final store = InMemoryQingsongConfigStore();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          notificationServiceProvider.overrideWithValue(NoopNotificationService()),
          qingsongConfigStoreProvider.overrideWithValue(store),
          qingsongNoticeCacheStoreProvider.overrideWithValue(MemoryQingsongNoticeCacheStore()),
          qingsongApiFactoryProvider.overrideWithValue((_, _) => _FakeApi()),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const MorePage()),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.text('截止前本地提醒');
    await tester.scrollUntilVisible(row, 200);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();

    final dialogScroll = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(find.text('3 天'), 100, scrollable: dialogScroll);
    await tester.tap(find.text('3 天'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text('7 天'), 100, scrollable: dialogScroll);
    await tester.tap(find.text('7 天'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final saved = await store.load();
    expect(saved.deadlineReminderMinutes, [30, 120, 1440, 4320, 10080]);
    final reloaded = QingsongConfig.fromJson(saved.toJson());
    expect(reloaded.deadlineReminderMinutes, [30, 120, 1440, 4320, 10080]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}
