import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../domain/models/qingsong_notice.dart';
import 'qingsong_client.dart';
import 'qingsong_relay_crypto.dart';

/// 手机端保存的「轻松日程」连接配置（docs/QINGSONG_INTEGRATION.md §6）。
class QingsongConfig {
  const QingsongConfig({
    this.pendingNoticeEdits=const [],
    this.pendingDeleteIds=const [],
    this.hiddenNoticeIds=const [],
    this.lastSyncAt,
    this.address = '',
    this.token = '',
    this.autoSync = true,
    this.relayUrl = defaultRelayUrl,
    this.relaySecret = '',
    this.connectionMode = 'auto',
    this.deadlineReminderEnabled = true,
    this.deadlineReminderMinutes = const [1440, 120, 30],
    this.pushAlertEnabled = true,
    this.backgroundSyncEnabled = true,
    this.realtimeForegroundService = false,
    this.lastTransport = '',
    this.lastRelayEventId = '',
    this.notifiedPushIds = const <String>[],
    this.lastSnapshotAt = 0,
    this.clientDeviceId = '',
    this.syncTombstones = const <SyncTombstone>[],
  });
  final List<QingsongNotice> pendingNoticeEdits;
  final List<String> pendingDeleteIds;
  final List<String> hiddenNoticeIds;
  final int? lastSyncAt;
  final String address;
  final String token;
  final bool autoSync;
  final String relayUrl;
  final String relaySecret;
  final String connectionMode;
  final bool deadlineReminderEnabled;
  final List<int> deadlineReminderMinutes;
  final bool pushAlertEnabled;
  final bool backgroundSyncEnabled;
  final bool realtimeForegroundService;
  final String lastTransport;
  final String lastRelayEventId;
  final List<String> notifiedPushIds;
  final int lastSnapshotAt;
  final String clientDeviceId;
  final List<SyncTombstone> syncTombstones;

  Uri? get baseUri => normalizeQingsongAddress(address);
  bool get hasLanConfig => baseUri != null && token.trim().isNotEmpty;
  bool get hasRelayConfig =>
      validRelaySecret(relaySecret.trim()) && normalizeRelayUrl(relayUrl) != null;
  bool get isConfigured => hasLanConfig || hasRelayConfig;
  bool get useRelay => hasRelayConfig && connectionMode != 'lan';
  bool get useLan => hasLanConfig && connectionMode != 'relay';

  static List<String> recentPushIds(Iterable<String> ids) =>
      ids.toList().reversed.toSet().take(100).toList().reversed.toList();

  static List<SyncTombstone> recentTombstones(Iterable<SyncTombstone> items) {
    final byId = <String, SyncTombstone>{};
    for (final item in items) {
      if (item.id.isEmpty) continue;
      final prev = byId[item.id];
      if (prev == null || item.deletedAt > prev.deletedAt) {
        byId[item.id] = item;
      }
    }
    final sorted = byId.values.toList()
      ..sort((a, b) {
        final cmp = b.deletedAt.compareTo(a.deletedAt);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
    return sorted.length <= 200 ? sorted : sorted.sublist(0, 200);
  }

  QingsongConfig copyWith({
    List<QingsongNotice>? pendingNoticeEdits,
    List<String>? pendingDeleteIds,
    List<String>? hiddenNoticeIds,
    int? lastSyncAt,
    bool clearLastSyncAt = false,
    String? address,
    String? token,
    bool? autoSync,
    String? relayUrl,
    String? relaySecret,
    String? connectionMode,
    bool? deadlineReminderEnabled,
    List<int>? deadlineReminderMinutes,
    bool? pushAlertEnabled,
    bool? backgroundSyncEnabled,
    bool? realtimeForegroundService,
    String? lastTransport,
    String? lastRelayEventId,
    List<String>? notifiedPushIds,
    int? lastSnapshotAt,
    String? clientDeviceId,
    List<SyncTombstone>? syncTombstones,
  }) {
    final changed =
        (relaySecret != null && relaySecret != this.relaySecret) ||
        (relayUrl != null && relayUrl != this.relayUrl);
    return QingsongConfig(
      pendingNoticeEdits:pendingNoticeEdits??this.pendingNoticeEdits,
      pendingDeleteIds:pendingDeleteIds??this.pendingDeleteIds,
      hiddenNoticeIds:hiddenNoticeIds??this.hiddenNoticeIds,
      lastSyncAt: clearLastSyncAt || changed ? null : (lastSyncAt ?? this.lastSyncAt),
      address: address ?? this.address,
      token: token ?? this.token,
      autoSync: autoSync ?? this.autoSync,
      relayUrl: relayUrl ?? this.relayUrl,
      relaySecret: relaySecret ?? this.relaySecret,
      connectionMode: connectionMode ?? this.connectionMode,
      deadlineReminderEnabled: deadlineReminderEnabled ?? this.deadlineReminderEnabled,
      deadlineReminderMinutes: deadlineReminderMinutes ?? this.deadlineReminderMinutes,
      pushAlertEnabled: pushAlertEnabled ?? this.pushAlertEnabled,
      backgroundSyncEnabled: backgroundSyncEnabled ?? this.backgroundSyncEnabled,
      realtimeForegroundService: realtimeForegroundService ?? this.realtimeForegroundService,
      lastTransport: changed ? '' : lastTransport ?? this.lastTransport,
      lastRelayEventId: changed ? '' : lastRelayEventId ?? this.lastRelayEventId,
      notifiedPushIds: changed
          ? const <String>[]
          : recentPushIds(notifiedPushIds ?? this.notifiedPushIds),
      lastSnapshotAt: changed ? 0 : lastSnapshotAt ?? this.lastSnapshotAt,
      clientDeviceId: clientDeviceId ?? this.clientDeviceId,
      syncTombstones: changed
          ? const <SyncTombstone>[]
          : recentTombstones(syncTombstones ?? this.syncTombstones),
    );
  }

  Map<String, dynamic> toJson() => {
    if (lastSyncAt != null) 'lastSyncAt': lastSyncAt,
    'pendingNoticeEdits':[for(final n in pendingNoticeEdits)n.toJson()],
    'pendingDeleteIds':pendingDeleteIds,
    'hiddenNoticeIds':hiddenNoticeIds,
    'address': address,
    'token': token,
    'autoSync': autoSync,
    'relayUrl': relayUrl,
    'relaySecret': relaySecret,
    'connectionMode': connectionMode,
    'deadlineReminderEnabled': deadlineReminderEnabled,
    'deadlineReminderMinutes': deadlineReminderMinutes,
    'pushAlertEnabled': pushAlertEnabled,
    'backgroundSyncEnabled': backgroundSyncEnabled,
    'realtimeForegroundService': realtimeForegroundService,
    'lastTransport': lastTransport,
    'lastRelayEventId': lastRelayEventId,
    'notifiedPushIds': recentPushIds(notifiedPushIds),
    'lastSnapshotAt': lastSnapshotAt,
    'clientDeviceId': clientDeviceId,
    'syncTombstones': [for (final t in recentTombstones(syncTombstones)) t.toJson()],
  };

  factory QingsongConfig.fromJson(Map<String, dynamic> json) {
    String string(String key, [String fallback = '']) =>
        json[key] is String ? (json[key] as String).trim() : fallback;
    List<dynamic> list(String key)=>json[key] is List ? json[key] as List : const [];
    final ids = json['notifiedPushIds'];
    final minutes = json['deadlineReminderMinutes'];
    final last = json['lastSyncAt'];
    return QingsongConfig(
      pendingNoticeEdits:list('pendingNoticeEdits').map(QingsongNotice.tryParse).whereType<QingsongNotice>().toList(),
      pendingDeleteIds:list('pendingDeleteIds').whereType<String>().toList(),
      hiddenNoticeIds:list('hiddenNoticeIds').whereType<String>().toList(),
      lastSyncAt: last is num ? last.toInt() : null,
      address: string('address', ''),
      token: string('token').toUpperCase(),
      autoSync: json['autoSync'] is bool ? json['autoSync'] as bool : true,
      relayUrl: string('relayUrl', defaultRelayUrl),
      relaySecret: string('relaySecret', ''),
      connectionMode: const ['lan', 'relay'].contains(json['connectionMode'])
          ? string('connectionMode')
          : 'auto',
      deadlineReminderEnabled: json['deadlineReminderEnabled'] is bool
          ? json['deadlineReminderEnabled'] as bool
          : true,
      deadlineReminderMinutes: minutes is List
          ? minutes.whereType<int>().where((m) => m > 0 && m <= 10080).toSet().toList()
          : const [1440, 120, 30],
      pushAlertEnabled: json['pushAlertEnabled'] is bool ? json['pushAlertEnabled'] as bool : true,
      backgroundSyncEnabled: json['backgroundSyncEnabled'] is bool
          ? json['backgroundSyncEnabled'] as bool
          : true,
      realtimeForegroundService: json['realtimeForegroundService'] is bool
          ? json['realtimeForegroundService'] as bool
          : false,
      lastTransport: string('lastTransport', ''),
      lastRelayEventId: string('lastRelayEventId', ''),
      notifiedPushIds: ids is List ? recentPushIds(ids.whereType<String>()) : const [],
      lastSnapshotAt: json['lastSnapshotAt'] is int ? json['lastSnapshotAt'] as int : 0,
      clientDeviceId: string('clientDeviceId', ''),
      syncTombstones: recentTombstones(
        list('syncTombstones').map(SyncTombstone.tryParse).whereType<SyncTombstone>(),
      ),
    );
  }
}

/// 持久化抽象，测试里用内存实现替代。
abstract class QingsongConfigStore {
  Future<QingsongConfig> load();
  Future<void> save(QingsongConfig config);
}

class FileQingsongConfigStore implements QingsongConfigStore {
  static const _fileName = 'qingsong_config.json';

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  @override
  Future<QingsongConfig> load() async {
    if (kIsWeb) return const QingsongConfig();
    try {
      final f = await _file();
      if (!await f.exists()) return const QingsongConfig();
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is Map<String, dynamic>) {
        return QingsongConfig.fromJson(decoded);
      }
    } catch (e) {
      debugPrint('Failed to load qingsong config: $e');
    }
    return const QingsongConfig();
  }

  @override
  Future<void> save(QingsongConfig config) async {
    if (kIsWeb) return;
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      final temp=File('${f.path}.tmp');
      await temp.writeAsString(jsonEncode(config.toJson()),flush:true);
      await temp.rename(f.path);
    } catch (e) {
      debugPrint('Failed to save qingsong config: $e');
    }
  }
}

class InMemoryQingsongConfigStore implements QingsongConfigStore {
  InMemoryQingsongConfigStore([this._config = const QingsongConfig()]);

  QingsongConfig _config;

  @override
  Future<QingsongConfig> load() async => _config;

  @override
  Future<void> save(QingsongConfig config) async {
    _config = config;
  }
}
