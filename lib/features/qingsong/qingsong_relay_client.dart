import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/models/agenda_item.dart';
import '../../domain/models/qingsong_notice.dart';
import '../../domain/services/multi_device_merge.dart';
import 'qingsong_client.dart';
import 'qingsong_relay_crypto.dart';

const lanTransport = '局域网直连';
const relayTransport = '跨网加密通道';
const mailboxTransport = '离线加密信箱';
typedef StatusChange = ({String id, String status});
typedef Envelope = Map<String, dynamic>;

class QingsongPushAlert {
  const QingsongPushAlert(
    this.id,
    this.title,
    this.body,
    this.noticeId, {
    this.timestamp,
  });
  final String id;
  final String title;
  final String body;
  final String? noticeId;
  final int? timestamp;

  static QingsongPushAlert? parse(Object? value, {int? timestamp}) {
    if (value is! Map || value['id'] is! String || value['id'] == '') return null;
    return QingsongPushAlert(
      value['id'] as String,
      value['title']?.toString() ?? '轻松日程',
      value['body']?.toString() ?? '',
      value['noticeId']?.toString(),
      timestamp: timestamp,
    );
  }
}

class RelaySnapshot {
  const RelaySnapshot({
    required this.notices,
    this.createdMap = const {},
    this.pushAlerts = const [],
    this.lastEventId = '',
    this.serverTime = 0,
    this.fromOfflineMailbox = false,
    this.hasSnapshot = true,
    this.warnings = const [],
    this.syncMode = '',
    this.originDeviceId = '',
    this.originDeviceName = '',
    this.tombstones = const [],
  });
  final List<QingsongNotice> notices;
  final Map<String, String> createdMap;
  final List<QingsongPushAlert> pushAlerts;
  final String lastEventId;
  final int serverTime;
  final bool fromOfflineMailbox;
  final bool hasSnapshot;
  final List<String> warnings;
  final String syncMode;
  final String originDeviceId;
  final String originDeviceName;
  final List<SyncTombstone> tombstones;

  bool get isMergeMode => syncMode == 'merge' || originDeviceId.isNotEmpty;

  static RelaySnapshot? parse(Envelope data, {String eventId = ''}) {
    final raw = data['notices'];
    if (raw is! List) return null;
    final notices = raw.map(QingsongNotice.tryParse).whereType<QingsongNotice>().toList();
    if (notices.length != raw.length) return null;
    final ts = data['serverTime'] ?? data['ts'] ?? data['updatedAt'];
    final serverTime = ts is num ? ts.toInt() : 0;
    final push = QingsongPushAlert.parse(
      data['push'],
      timestamp: serverTime > 0 ? serverTime : null,
    );
    final ids = data['createdMap'];
    final errors = data['errors'];
    final warnings = data['warnings'];
    final syncMode = data['syncMode'] is String ? (data['syncMode'] as String).trim() : '';
    final originDeviceId =
        data['originDeviceId'] is String ? (data['originDeviceId'] as String).trim() : '';
    final originDeviceName =
        data['originDeviceName'] is String ? (data['originDeviceName'] as String).trim() : '';
    final rawTombstones = data['tombstones'];
    final tombstones = rawTombstones is List
        ? rawTombstones.map(SyncTombstone.tryParse).whereType<SyncTombstone>().toList()
        : const <SyncTombstone>[];
    return RelaySnapshot(
      notices: notices,
      lastEventId: eventId,
      serverTime: serverTime,
      pushAlerts: [?push],
      syncMode: syncMode,
      originDeviceId: originDeviceId,
      originDeviceName: originDeviceName,
      tombstones: tombstones,
      createdMap: {
        if (ids is Map)
          for (final e in ids.entries)
            if (e.key is String && e.value is String && e.value != '')
              e.key as String: e.value as String,
      },
      warnings: [
        if (data['warning'] != null) data['warning'].toString(),
        if (warnings is List)
          for (final w in warnings) w.toString(),
        if (errors is List)
          for (final e in errors) e.toString(),
      ],
    );
  }
}

abstract interface class QingsongRelayExtensions implements QingsongApi {
  String get lastTransport;
  Future<RelaySnapshot> syncAll({
    List<AgendaItem> createItems = const [],
    List<StatusChange> statusChanges = const [],
    List<NoticeUpdatePatch> updateItems = const [],
    List<String> deleteIds = const [],
    String? clientDeviceId,
    List<QingsongNotice> relayNotices = const [],
    List<SyncTombstone> tombstones = const [],
    bool mergeMode = false,
  });
  Future<String> triggerRemoteOrganize({String? extractStrength});
}

class QingsongRelayClient implements QingsongRelayExtensions {
  QingsongRelayClient({
    required this.secret,
    String relayUrl = defaultRelayUrl,
    this.timeout = const Duration(seconds: 15),
    HttpClient Function()? httpClientFactory,
  }) : _url = normalizeRelayUrl(relayUrl) ?? (throw const QingsongException('中继服务器地址无效')),
       _factory = httpClientFactory ?? HttpClient.new;
  final String secret;
  final String _url;
  final Duration timeout;
  final HttpClient Function() _factory;
  late final _material = deriveRelayMaterial(secret);
  @override
  String lastTransport = relayTransport;

  Future<HttpClientResponse> _open(HttpClient client, {required bool live, String? since}) async {
    final topic = (await _material).pc2phoneTopic;
    final params = <String, String>{
      if (!live) 'poll': '1',
      if (since != null && since.isNotEmpty) 'since': since else if (!live) 'since': '12h',
    };
    final base = Uri.parse('$_url/$topic/${live ? 'sse' : 'json'}');
    final uri = params.isEmpty ? base : base.replace(queryParameters: params);
    final request = await client.getUrl(uri).timeout(timeout);
    if (live) {
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    }
    final response = await request.close().timeout(timeout);
    _check(response);
    return response;
  }

  void _check(HttpClientResponse response) {
    if (response.statusCode == 429) {
      throw const QingsongException(
        '中继服务器限流（HTTP 429），请在电脑端「设置 → 手机互联与推送」切换备用中继后重新扫码',
        statusCode: 429,
      );
    }
    if (response.statusCode ~/ 100 != 2) {
      throw QingsongException(
        '中继服务器错误（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
  }

  Stream<({String id, Envelope data})> _events(HttpClientResponse response) async* {
    final assembler = QingsongChunkAssembler();
    final lines = response.transform(utf8.decoder).transform(const LineSplitter());
    await for (var line in lines.timeout(const Duration(seconds: 90))) {
      if (line.startsWith('data:')) line = line.substring(5).trimLeft();
      if (!line.startsWith('{')) continue;
      try {
        final event = jsonDecode(line);
        if (event is! Map || event['event'] != 'message' || event['message'] is! String) continue;
        final blob = assembler.add(event['message'] as String);
        if (blob == null) continue;
        final data = await decryptRelayBlob(blob, secret: secret, direction: 'pc2phone');
        if (data != null) yield (id: event['id']?.toString() ?? '', data: data);
      } on FormatException {
        continue;
      }
    }
  }

  Future<void> _post(HttpClient client, Envelope envelope) async {
    final topic = (await _material).phone2pcTopic;
    final frames = await encryptRelayEnvelope(envelope, secret: secret, direction: 'phone2pc');
    for (final frame in frames) {
      final request = await client.postUrl(Uri.parse('$_url/$topic'));
      request.headers
        ..contentType = ContentType('text', 'plain', charset: 'utf-8')
        ..set('Cache', 'yes')
        ..set('Title', 'qs2');
      request.add(utf8.encode(frame));
      final response = await request.close();
      _check(response);
      await response.drain<void>();
    }
  }

  Future<Envelope> _request(String type, String reply, Envelope fields) async {
    final client = _factory()..connectionTimeout = timeout;
    final id = relayMessageId();
    Future<Envelope> exchange() async {
      // Subscribe before publishing so even an immediate response is buffered.
      final response = await _open(client, live: true);
      await _post(client, {
        'v': 2,
        'id': id,
        'type': type,
        'ts': DateTime.now().millisecondsSinceEpoch,
        ...fields,
      });
      await for (final event in _events(response)) {
        final data = event.data;
        if (data['replyTo'] != id || data['type'] != reply) continue;
        if (data['ok'] == false) throw QingsongException(data['message']?.toString() ?? '电脑未能完成请求');
        lastTransport = relayTransport;
        return data;
      }
      throw TimeoutException('电脑未响应');
    }

    try {
      return await exchange().timeout(timeout);
    } on IOException {
      throw const QingsongException('无法连接中继服务器，请检查网络和中继地址');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<QingsongPing> ping() async {
    try {
      final data = await _request('ping', 'pong', {'client': 'ibetter', 'version': '1.8.0'});
      return QingsongPing(version: data['version']?.toString() ?? '?', protocol: 2);
    } on TimeoutException {
      await _offline();
      return const QingsongPing(version: '', protocol: 2);
    }
  }

  Future<RelaySnapshot> _offline() async {
    final snapshot = await fetchMailboxSnapshots();
    if (!snapshot.hasSnapshot) {
      throw const QingsongException('电脑未响应或中继受限，请确认电脑端已连接（若报 429 请切换备用中继后重扫）');
    }
    lastTransport = mailboxTransport;
    return snapshot;
  }

  Map<String, dynamic> _compactRelayNoticeJson(QingsongNotice n) => {
        'id': n.id,
        'title': n.title,
        'summary': n.summary,
        'detail': n.detail,
        'category': normalizeNoticeCategory(n.category),
        'deadline': n.deadline,
        'status': n.status,
        'group': n.group,
        'externalId': ?n.externalId,
        'createdAt': ?n.createdAt,
        'updatedAt': ?n.updatedAt,
        'archivedAt': ?n.archivedAt,
        'originDeviceId': ?n.originDeviceId,
      };

  @override
  Future<RelaySnapshot> syncAll({
    List<AgendaItem> createItems = const [],
    List<StatusChange> statusChanges = const [],
    List<NoticeUpdatePatch> updateItems = const [],
    List<String> deleteIds = const [],
    String? clientDeviceId,
    List<QingsongNotice> relayNotices = const [],
    List<SyncTombstone> tombstones = const [],
    bool mergeMode = false,
  }) async {
    final enableMerge = mergeMode || relayNotices.isNotEmpty || tombstones.isNotEmpty;
    try {
      final data = await _request('sync_request', 'sync_response', {
        'createItems': [
          for (final item in createItems)
            {
              'clientId': item.clientId,
              'title': item.title,
              'date': item.date,
              'time': item.timeLabel,
              'note': item.note,
              'category': normalizeNoticeCategory(item.category),
            },
        ],
        'updateItems': [for (final patch in updateItems) patch.toJson()],
        'deleteIds': deleteIds,
        'statusChanges': [
          for (final change in statusChanges) {'id': change.id, 'status': change.status},
        ],
        if (enableMerge) ...{
          'syncMode': 'merge',
          if (clientDeviceId != null && clientDeviceId.isNotEmpty)
            'clientDeviceId': clientDeviceId,
          'relayNotices': [for (final n in relayNotices) _compactRelayNoticeJson(n)],
          'tombstones': [for (final t in tombstones) t.toJson()],
        },
      });
      return RelaySnapshot.parse(data) ?? (throw const QingsongException('电脑返回的日程快照不完整'));
    } on TimeoutException {
      if (createItems.isNotEmpty || statusChanges.isNotEmpty || updateItems.isNotEmpty || deleteIds.isNotEmpty) {
        throw const QingsongException('电脑未确认，手机修改已保留，请稍后同步');
      }
      return _offline();
    }
  }

  Future<RelaySnapshot> fetchMailboxSnapshots({String? since}) async {
    const realEpochThresholdMs = 1000000000000;
    Future<RelaySnapshot> poll(String? cursorArg) async {
      final client = _factory()..connectionTimeout = timeout;
      try {
        final response = await _open(client, live: false, since: cursorArg);
        final snapshots = <({int order, RelaySnapshot snapshot})>[];
        final alerts = <String, QingsongPushAlert>{};
        var cursor = (cursorArg != null && cursorArg != '12h') ? cursorArg : '';
        var order = 0;
        await for (final event in _events(response)) {
          if (event.id.isNotEmpty) cursor = event.id;
          final type = event.data['type'];
          if (type != 'push_snapshot' && type != 'sync_response') continue;
          if (type == 'sync_response' && event.data['ok'] == false) continue;
          final next = RelaySnapshot.parse(event.data);
          if (next == null) continue;
          if (type == 'sync_response' && !next.isMergeMode) continue;
          snapshots.add((order: order++, snapshot: next));
          for (final alert in next.pushAlerts) {
            alerts[alert.id] = alert;
          }
        }
        if (snapshots.isEmpty) {
          return RelaySnapshot(
            notices: const [],
            serverTime: 0,
            hasSnapshot: false,
            pushAlerts: alerts.values.toList(),
            lastEventId: cursor,
            fromOfflineMailbox: true,
          );
        }
        final hasMergeMode = snapshots.any((entry) => entry.snapshot.isMergeMode);
        if (!hasMergeMode) {
          RelaySnapshot? latest;
          for (final entry in snapshots) {
            if (latest == null || entry.snapshot.serverTime >= latest.serverTime) {
              latest = entry.snapshot;
            }
          }
          return RelaySnapshot(
            notices: latest!.notices,
            serverTime: latest.serverTime,
            hasSnapshot: true,
            pushAlerts: alerts.values.toList(),
            lastEventId: cursor,
            fromOfflineMailbox: true,
          );
        }

        snapshots.sort((a, b) {
          final tsCmp = a.snapshot.serverTime.compareTo(b.snapshot.serverTime);
          return tsCmp != 0 ? tsCmp : a.order.compareTo(b.order);
        });

        var maxServerTime = 0;
        var maxSynthetic = 0;
        var hasRealEpoch = false;
        RelaySnapshot latestMerge = snapshots.last.snapshot;
        for (final entry in snapshots) {
          final s = entry.snapshot;
          if (s.serverTime >= maxServerTime) {
            maxServerTime = s.serverTime;
            if (s.isMergeMode) latestMerge = s;
          }
          if (s.serverTime >= realEpochThresholdMs) {
            hasRealEpoch = true;
          } else if (s.serverTime > maxSynthetic) {
            maxSynthetic = s.serverTime;
          }
          for (final t in s.tombstones) {
            if (t.deletedAt >= realEpochThresholdMs) {
              hasRealEpoch = true;
            } else if (t.deletedAt > maxSynthetic) {
              maxSynthetic = t.deletedAt;
            }
          }
        }
        final wallNow = DateTime.now().millisecondsSinceEpoch;
        final mergeNowMs = !hasRealEpoch && maxSynthetic > 0
            ? maxSynthetic
            : (maxServerTime > wallNow ? maxServerTime : wallNow);

        var mergedNotices = <QingsongNotice>[];
        var mergedTombstones = <SyncTombstone>[];
        for (final entry in snapshots) {
          final result = mergeMultiDeviceState(
            localNotices: mergedNotices,
            remoteNotices: entry.snapshot.notices,
            localTombstones: mergedTombstones,
            remoteTombstones: entry.snapshot.tombstones,
            nowMs: mergeNowMs,
          );
          mergedNotices = result.notices;
          mergedTombstones = result.tombstones;
        }

        return RelaySnapshot(
          notices: mergedNotices,
          tombstones: mergedTombstones,
          serverTime: maxServerTime,
          hasSnapshot: true,
          pushAlerts: alerts.values.toList(),
          lastEventId: cursor,
          fromOfflineMailbox: true,
          syncMode: 'merge',
          originDeviceId: latestMerge.originDeviceId,
          originDeviceName: latestMerge.originDeviceName,
        );
      } finally {
        client.close(force: true);
      }
    }

    try {
      try {
        return await poll(since).timeout(timeout);
      } on QingsongException catch (e) {
        if (e.statusCode == 400 && since != null && since.isNotEmpty && since != '12h') {
          return await poll('12h').timeout(timeout);
        }
        rethrow;
      }
    } on IOException {
      throw const QingsongException('无法读取加密信箱');
    }
  }

  Stream<RelaySnapshot> watchLiveEvents({String? since}) {
    final client = _factory();
    late final StreamController<RelaySnapshot> stream;
    Future<void> read() async {
      try {
        final response = await _open(client, live: true, since: since);
        await for (final event in _events(response)) {
          final type = event.data['type'];
          if (type != 'push_snapshot' && type != 'sync_response') continue;
          if (type == 'sync_response' && event.data['ok'] == false) continue;
          final snapshot = RelaySnapshot.parse(event.data, eventId: event.id);
          if (snapshot == null) continue;
          if (type == 'sync_response' && !snapshot.isMergeMode) continue;
          stream.add(snapshot);
        }
      } catch (error, trace) {
        if (stream.hasListener) stream.addError(error, trace);
      } finally {
        client.close(force: true);
        await stream.close();
      }
    }

    stream = StreamController(onListen: read, onCancel: () => client.close(force: true));
    return stream.stream;
  }

  @override
  Future<String> triggerRemoteOrganize({String? extractStrength}) async {
    try {
      final data = await _request('trigger_organize', 'organize_ack', {
        'extractStrength': extractStrength ?? 'standard',
      });
      return data['message']?.toString() ?? '已开始整理，完成后将自动推送到手机';
    } on TimeoutException {
      throw const QingsongException('电脑未响应，请确认电脑在线');
    }
  }

  @override
  Future<List<QingsongNotice>> fetchNotices() async => (await syncAll()).notices;
  @override
  Future<Map<String, String>> createItems(List<AgendaItem> items) async =>
      (await syncAll(createItems: items)).createdMap;
  @override
  Future<QingsongNotice?> updateNotice(String remoteId,{String? title, String? deadline, bool clearDeadline=false, String? category, String? note, String? status, int? updatedAt}) async {
    final patch=NoticeUpdatePatch(id:remoteId,title:title,deadline:deadline,clearDeadline:clearDeadline,category:category,note:note,status:status,updatedAt:updatedAt);
    final snapshot=await syncAll(updateItems:[patch]);
    final result=snapshot.notices.where(patch.matches).firstOrNull;
    if(result==null || snapshot.warnings.isNotEmpty) throw const QingsongException(unsupportedEditMessage);
    return result;
  }
  @override
  Future<void> deleteNotice(String remoteId) async {
    final snapshot=await syncAll(deleteIds:[remoteId]);
    if(snapshot.warnings.isNotEmpty || snapshot.notices.any((n)=>n.id==remoteId)) throw const QingsongException(unsupportedEditMessage);
  }

  @override
  Future<void> setStatus(String remoteId, {required bool done}) async {
    await setNoticeStatus(remoteId, done ? 'done' : 'todo');
  }

  @override
  Future<QingsongNotice?> setNoticeStatus(String remoteId, String status) async {
    final snapshot = await syncAll(statusChanges: [(id: remoteId, status: status)]);
    if (snapshot.warnings.isNotEmpty) throw QingsongException(snapshot.warnings.first);
    return snapshot.notices.where((n) => n.id == remoteId).firstOrNull;
  }
}
