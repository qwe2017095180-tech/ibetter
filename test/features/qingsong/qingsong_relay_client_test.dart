import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/features/qingsong/qingsong_adaptive_client.dart';
import 'package:ibetter/features/qingsong/qingsong_client.dart';
import 'package:ibetter/features/qingsong/qingsong_config.dart';
import 'package:ibetter/features/qingsong/qingsong_relay_client.dart';
import 'package:ibetter/features/qingsong/qingsong_relay_crypto.dart';

const secret = 'QingsongTestVectorSecret20261217';
const notice = {'id': 'n1', 'title': '实验报告', 'status': 'todo', 'deadline': '2026-12-18'};

class _Mailbox {
  late HttpServer server;
  late QingsongRelayMaterial keys;
  final chunks = QingsongChunkAssembler();
  final requests = <Envelope>[];
  final stored = <Envelope>[];
  final listeners = <HttpResponse>{};
  bool online = true;
  String get url => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    keys = await deriveRelayMaterial(secret);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(handle);
  }

  Future<void> send(Envelope data) async {
    final parts = await encryptRelayEnvelope(
      {'v': 2, 'id': 'm${stored.length}', ...data},
      secret: secret,
      direction: 'pc2phone',
    );
    for (final part in parts) {
      final event = {'event': 'message', 'id': 'e${stored.length}', 'time': 1, 'message': part};
      stored.add(event);
      for (final listener in listeners.toList()) {
        try {
          listener.write('data: ${jsonEncode(event)}\n\n');
        } catch (_) {
          listeners.remove(listener);
        }
      }
    }
  }

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    if (path.startsWith('/bridge/')) {
      response.statusCode = 503;
    } else if (path == '/${keys.pc2phoneTopic}/sse') {
      response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
      response.bufferOutput = false;
      listeners.add(response);
      response.done.then<void>(
        (_) {
          listeners.remove(response);
        },
        onError: (Object _) {
          listeners.remove(response);
        },
      );
      response.write('data: {"event":"open"}\n\n');
      if (request.uri.queryParameters['since'] == 'live') {
        await send({
          'type': 'push_snapshot',
          'notices': [notice],
          'ts': 5,
        });
      } else if (request.uri.queryParameters['since'] == 'live-merge') {
        await send({
          'type': 'sync_response',
          'ok': true,
          'notices': [notice],
          'ts': 10,
        });
        await send({
          'type': 'sync_response',
          'ok': false,
          'syncMode': 'merge',
          'originDeviceId': 'pc-win',
          'notices': [notice],
          'ts': 11,
        });
        await send({
          'type': 'sync_response',
          'ok': true,
          'syncMode': 'merge',
          'originDeviceId': 'pc-win',
          'originDeviceName': 'WinPC',
          'notices': [
            {
              'id': 'win-live-1',
              'title': '第二台电脑延迟响应',
              'status': 'todo',
              'deadline': '2026-12-20',
            },
          ],
          'tombstones': [
            {'id': 'del-1', 'deletedAt': 12},
          ],
          'ts': 12,
        });
      }
      return;
    } else if (path == '/${keys.pc2phoneTopic}/json') {
      expect(request.uri.queryParameters['poll'], '1');
      final since = request.uri.queryParameters['since'];
      expect(since, isNotNull);
      if (since == 'bad-cursor') {
        response.statusCode = 400;
      } else {
        final index = stored.indexWhere((e) => e['id'] == since);
        for (final event in stored.skip(index + 1)) {
          response.writeln(jsonEncode(event));
        }
      }
    } else {
      expect(path, '/${keys.phone2pcTopic}');
      expect(request.method, 'POST');
      expect(request.headers.value('Cache'), 'yes');
      expect(request.headers.value('Title'), 'qs2');
      expect(request.headers.contentType!.mimeType, 'text/plain');
      final blob = chunks.add(await utf8.decoder.bind(request).join());
      if (blob != null) {
        final data = (await decryptRelayBlob(blob, secret: secret, direction: 'phone2pc'))!;
        requests.add(data);
        if (online) {
          final reply = {'replyTo': data['id'], 'ts': 1, 'ok': true};
          switch (data['type']) {
            case 'ping':
              await send({'type': 'pong', 'replyTo': 'wrong', 'version': 'bad'});
              await send({...reply, 'type': 'pong', 'version': '1.4.0', 'protocol': 2});
            case 'sync_request':
              await send({
                ...reply,
                'type': 'sync_response',
                'notices': [notice],
                'createdMap': {'ib-a': 'n1'},
              });
            case 'trigger_organize':
              await send({...reply, 'type': 'organize_ack', 'message': '开始整理', 'started': true});
            default:
              fail('Unexpected request');
          }
        }
      }
    }
    await response.close();
  }
}

void main() {
  late _Mailbox box;
  late QingsongRelayClient relay;
  setUp(() async {
    box = _Mailbox();
    await box.start();
    relay = QingsongRelayClient(secret: secret, relayUrl: box.url);
  });
  tearDown(() => box.server.close(force: true));

  test('matches replies, sends one atomic sync and triggers remote organize', () async {
    expect((await relay.ping()).version, '1.4.0');
    expect(box.requests.first['version'], '1.8.0');
    final snapshot = await relay.syncAll(
      createItems: const [
        AgendaItem(id: 1, date: '2026-12-18', title: '实验报告', clientId: 'ib-a', minutesOfDay: 1080),
      ],
      updateItems: const [
        NoticeUpdatePatch(
          id: 'n1',
          title: '实验报告修改',
          deadline: '2026-12-19 20:00',
          category: '作业',
          note: '带 U 盘',
          status: 'todo',
        ),
      ],
      deleteIds: const ['n-del'],
      statusChanges: const [(id: 'n0', status: 'done')],
    );
    expect(box.requests, hasLength(2));
    expect(box.requests.last['createItems'][0]['time'], '18:00');
    expect(box.requests.last['updateItems'][0]['deadline'], '2026-12-19 20:00');
    expect(box.requests.last['deleteIds'], ['n-del']);
    expect(box.requests.last['statusChanges'], [
      {'id': 'n0', 'status': 'done'},
    ]);
    expect(box.requests.last.containsKey('syncMode'), isFalse);
    expect(box.requests.last.containsKey('relayNotices'), isFalse);
    expect(box.requests.last.containsKey('tombstones'), isFalse);
    expect(snapshot.createdMap, {'ib-a': 'n1'});
    expect(snapshot.notices.single.title, '实验报告');
    expect(await relay.triggerRemoteOrganize(), '开始整理');
    expect(box.requests.last['extractStrength'], 'standard');
    final live = await relay
        .watchLiveEvents(since: 'live')
        .first
        .timeout(const Duration(seconds: 3));
    expect(live.notices.single.id, 'n1');
  });

  test(
    'offline mailbox returns latest notices and unread pushes without acknowledging writes',
    () async {
      box.online = false;
      await box.send({
        'ts': 1,
        'type': 'push_snapshot',
        'notices': [],
        'push': {'id': 'p', 'title': '汇总', 'body': '今日'},
      });
      await box.send({
        'ts': 2,
        'type': 'push_snapshot',
        'notices': [notice],
        'push': null,
      });
      final cached = await relay.fetchMailboxSnapshots();
      expect(cached.pushAlerts.single.title, '汇总');
      expect(cached.pushAlerts.single.timestamp, 1);
      expect(cached.notices.single.title, '实验报告');
      expect(cached.lastEventId, 'e1');
      expect((await relay.fetchMailboxSnapshots(since: cached.lastEventId)).hasSnapshot, isFalse);
      final recovered = await relay.fetchMailboxSnapshots(since: 'bad-cursor');
      expect(recovered.hasSnapshot, isTrue);
      expect(recovered.lastEventId, 'e1');
      final short = QingsongRelayClient(
        secret: secret,
        relayUrl: box.url,
        timeout: const Duration(milliseconds: 500),
      );
      expect((await short.syncAll()).fromOfflineMailbox, isTrue);
      await short.ping();
      expect(short.lastTransport, mailboxTransport);
      await expectLater(
        short.syncAll(statusChanges: [(id: 'n1', status: 'done')]),
        throwsA(isA<QingsongException>()),
      );
    },
  );

  test('automatic fallback and strict modes', () async {
    final config = QingsongConfig(
      address: box.url,
      token: 'ABCD1234',
      relayUrl: box.url,
      relaySecret: secret,
    );
    final client = QingsongAdaptiveClient(config);
    expect((await client.ping()).version, '1.4.0');
    expect(client.lastTransport, relayTransport);
    expect((await client.syncAll()).notices.single.id, 'n1');
    await expectLater(
      QingsongAdaptiveClient(config.copyWith(connectionMode: 'lan')).ping(),
      throwsA(isA<QingsongException>()),
    );
    expect(box.requests, hasLength(2));
    expect(
      (await QingsongAdaptiveClient(config.copyWith(connectionMode: 'relay')).ping()).protocol,
      2,
    );
  });

  test('empty mailbox catch-up does not persist relative 12h duration as event cursor', () async {
    final empty = await relay.fetchMailboxSnapshots(since: '12h');
    expect(empty.hasSnapshot, isFalse);
    expect(empty.lastEventId, isEmpty);
  });

  test('fetchMailboxSnapshots merges multi-PC snapshots from pc-mac and pc-win', () async {
    box.online = false;
    await box.send({
      'ts': 1000,
      'type': 'push_snapshot',
      'syncMode': 'merge',
      'originDeviceId': 'pc-mac',
      'originDeviceName': 'MacBook',
      'notices': [
        {
          'id': 'mac-1',
          'title': 'Mac 微信群通知',
          'status': 'todo',
          'deadline': '2026-12-20',
          'updatedAt': 1000,
          'originDeviceId': 'pc-mac',
        },
        {
          'id': 'shared-del',
          'title': '稍后被 Win 删除的卡片',
          'status': 'new',
          'deadline': '2026-12-21',
          'updatedAt': 900,
          'originDeviceId': 'pc-mac',
        },
      ],
      'tombstones': const <Map<String, dynamic>>[],
      'push': {'id': 'p-mac', 'title': 'Mac 新日程', 'body': 'Mac 推送'},
    });
    await box.send({
      'ts': 2000,
      'type': 'push_snapshot',
      'syncMode': 'merge',
      'originDeviceId': 'pc-win',
      'originDeviceName': 'WinPC',
      'notices': [
        {
          'id': 'win-1',
          'title': 'Win 微信群通知',
          'status': 'new',
          'deadline': '2026-12-22',
          'updatedAt': 2000,
          'originDeviceId': 'pc-win',
        },
      ],
      'tombstones': [
        {'id': 'shared-del', 'deletedAt': 1500},
      ],
      'push': {'id': 'p-win', 'title': 'Win 新日程', 'body': 'Win 推送'},
    });

    final merged = await relay.fetchMailboxSnapshots();
    expect(merged.hasSnapshot, isTrue);
    expect(merged.fromOfflineMailbox, isTrue);
    expect(merged.isMergeMode, isTrue);
    expect(merged.serverTime, 2000);
    expect(merged.notices.map((n) => n.id).toSet(), {'mac-1', 'win-1'});
    expect(merged.tombstones, [const SyncTombstone(id: 'shared-del', deletedAt: 1500)]);
    expect(merged.pushAlerts.map((a) => a.id).toSet(), {'p-mac', 'p-win'});
  });

  test('syncAll attaches merge relay payload and watchLiveEvents emits merge sync_response', () async {
    await relay.syncAll(
      clientDeviceId: 'phone-0123456789abcdef',
      relayNotices: const [
        QingsongNotice(
          id: 'mac-relay-1',
          title: 'Mac 离线接力任务',
          deadline: '2026-12-25',
          status: 'todo',
          originDeviceId: 'pc-mac',
        ),
      ],
      tombstones: const [SyncTombstone(id: 'del-old', deletedAt: 1798000000000)],
      mergeMode: true,
    );
    final req = box.requests.last;
    expect(req['syncMode'], 'merge');
    expect(req['clientDeviceId'], 'phone-0123456789abcdef');
    expect((req['relayNotices'] as List).single['id'], 'mac-relay-1');
    expect((req['tombstones'] as List).single['id'], 'del-old');

    final liveMerge = await relay
        .watchLiveEvents(since: 'live-merge')
        .first
        .timeout(const Duration(seconds: 3));
    expect(liveMerge.isMergeMode, isTrue);
    expect(liveMerge.originDeviceId, 'pc-win');
    expect(liveMerge.originDeviceName, 'WinPC');
    expect(liveMerge.notices.single.id, 'win-live-1');
    expect(liveMerge.tombstones, [const SyncTombstone(id: 'del-1', deletedAt: 12)]);
  });
}
