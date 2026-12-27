import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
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
    expect(box.requests.first['version'], '1.7.6');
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
}
