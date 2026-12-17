import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/features/qingsong/qingsong_config.dart';
import 'package:ibetter/features/qingsong/qingsong_relay_crypto.dart';

const secret = 'QingsongTestVectorSecret20261217';
const frame =
    'qs2.abc123def456.1.1.ABEiM0RVZneImaq7SRv_b8gMlehIwYlAgHMkHZPpEbKd_t_gIi0jlg5xMu-J2pcCK59ME-9s2KuYKDRh46fkjpyK9gJ77-d6E0uRh6g6INi_OLCywv-PVWc9fUdQ_Hpv2dygXPDnSsYRQ0TrvEo7BXCqZAZ4db37dAVY';
void main() {
  test('HKDF and Node GCM/gzip vector', () async {
    final m = await deriveRelayMaterial(' $secret ');
    expect(m.prkHex, '6a01f948bedfbb6b98f442af73b72d1925c25ab5de93a973e8a1b79847611529');
    expect(m.pc2phoneTopic, 'qs2-d-49602a5e619a7e39deab5e7b1d15d511');
    expect(m.phone2pcTopic, 'qs2-u-6a90e3a91f9001a82726e9acb4347092');
    expect(m.aesKeyHex, '3c550be681a2d6b6b239e349c6c72f9d168cc985cab04bca9b55640cf270ecdf');
    final blob = QingsongChunkAssembler().add(frame)!;
    final iv = List.generate(12, (i) => 17 * i);
    expect(base64Url.decode(base64Url.normalize(blob)).take(12), iv);
    final decoded = await decryptRelayBlob(blob, secret: secret, direction: 'phone2pc');
    expect(
      jsonEncode(decoded),
      '{"v":2,"id":"vec-1","type":"ping","ts":1797491200000,"client":"ibetter","version":"1.7.0"}',
    );
    final encoded = await encryptRelayEnvelope(
      decoded!,
      secret: secret,
      direction: 'phone2pc',
      ivOverride: iv,
      msgIdOverride: 'abc123def456',
    );
    expect(encoded.single, startsWith('qs2.abc123def456.1.1.ABEiM0RVZneImaq7'));
    expect(await decryptRelayBlob(blob, secret: '${secret}x', direction: 'phone2pc'), isNull);
    expect(await decryptRelayBlob(blob, secret: secret, direction: 'pc2phone'), isNull);
    expect(
      await decryptRelayBlob(blob.replaceRange(18, 19, 'A'), secret: secret, direction: 'phone2pc'),
      isNull,
    );
    expect(await decryptRelayBlob('??', secret: secret, direction: 'phone2pc'), isNull);
  });

  test('out of order chunks, expiry, bounded count', () async {
    final random = Random(5);
    final data = {
      'v': 2,
      'title': base64Url.encode(List.generate(9000, (_) => random.nextInt(256))),
    };
    final frames = await encryptRelayEnvelope(data, secret: secret, direction: 'pc2phone');
    expect(frames.length, greaterThan(1));
    expect(frames.map((f) => f.split('.').last.length), everyElement(lessThanOrEqualTo(2400)));
    var now = DateTime(2026);
    final chunks = QingsongChunkAssembler(clock: () => now);
    expect(chunks.add('qs2.012345abcdef.1.33.AAAA'), isNull);
    expect(chunks.add(frames.first), isNull);
    now = now.add(const Duration(minutes: 5));
    for (final f in frames.skip(1).toList().reversed) {
      expect(chunks.add(f), isNull);
    }
    final blob = chunks.add(frames.first)!;
    expect(
      await decryptRelayBlob(base64Url.normalize(blob), secret: secret, direction: 'pc2phone'),
      data,
    );
  });

  test('pairing, validation, legacy config defaults and bounded deduplication', () {
    const basic = 'qingsong://pair?v=2&s=$secret';
    expect(parseQingsongPairingInput(basic)!.relayUrl, 'https://ntfy.sh');
    final pair = parseQingsongPairingInput(
      '$basic&r=https%3A%2F%2Frelay.test%2F&t=abcd1234&lan=192.168.1.8%3A7790',
    )!;
    expect(pair.secret, secret);
    expect(pair.lanAddress, '192.168.1.8:7790');
    expect(pair.lanToken, 'ABCD1234');
    expect(pair.relayUrl, 'https://relay.test');
    for (final bad in [
      '',
      'qingsong://pair?v=2&s=bad',
      'qingsong://pair?v=1&s=$secret',
      '$basic&r=ftp://relay',
      '$basic&lan=abc',
      '$basic&t=1',
      '$basic&s=$secret',
    ]) {
      expect(parseQingsongPairingInput(bad), isNull);
    }
    final c = QingsongConfig.fromJson({'address': '127.0.0.1', 'token': 'abcd1234'});
    expect(c.hasLanConfig, isTrue);
    expect(c.hasRelayConfig, isFalse);
    expect(c.deadlineReminderMinutes, [1440, 120, 30]);
    final changed = c.copyWith(relaySecret: secret, notifiedPushIds: ['old']);
    expect(changed.notifiedPushIds, isEmpty);
    final saved = changed.copyWith(notifiedPushIds: List.generate(120, (i) => '$i'));
    expect(QingsongConfig.fromJson(saved.toJson()).notifiedPushIds.first, '20');
  });
}
