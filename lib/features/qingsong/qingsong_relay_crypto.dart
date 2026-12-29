import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

const defaultRelayUrl = 'https://ntfy.sh';
const _chunkSize = 2400;
const _maxParts = 32;
final _random = Random.secure();
List<int> _bytes(int size) => List.generate(size, (_) => _random.nextInt(256));
String _hex(List<int> bytes) => bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
String relayMessageId() => _hex(_bytes(6));
String generateClientDeviceId() => 'phone-${_hex(_bytes(8))}';

class QingsongRelayMaterial {
  const QingsongRelayMaterial(this.prkHex, this.pc2phoneTopic, this.phone2pcTopic, this.aesKey);
  final String prkHex;
  final String pc2phoneTopic;
  final String phone2pcTopic;
  final List<int> aesKey;
  String get aesKeyHex => _hex(aesKey);
}

Future<QingsongRelayMaterial> deriveRelayMaterial(String secret) async {
  final hmac = Hmac.sha256();
  final prk = await hmac.calculateMac(
    utf8.encode(secret.trim()),
    secretKey: SecretKey(utf8.encode('qingsong-rili-e2ee-v2-salt')),
  );
  Future<List<int>> expand(String info, int length) async {
    final mac = await hmac.calculateMac([...utf8.encode(info), 1], secretKey: SecretKey(prk.bytes));
    return mac.bytes.sublist(0, length);
  }

  return QingsongRelayMaterial(
    _hex(prk.bytes),
    'qs2-d-${_hex(await expand('qingsong:topic:pc2phone:v2', 16))}',
    'qs2-u-${_hex(await expand('qingsong:topic:phone2pc:v2', 16))}',
    await expand('qingsong:aes256gcm:v2', 32),
  );
}

List<int> _aad(String direction) {
  if (direction != 'pc2phone' && direction != 'phone2pc') {
    throw ArgumentError('Invalid relay direction');
  }
  return utf8.encode('qs2:$direction');
}

Future<List<String>> encryptRelayEnvelope(
  Map<String, dynamic> envelope, {
  required String secret,
  required String direction,
  List<int>? ivOverride,
  String? msgIdOverride,
}) async {
  final material = await deriveRelayMaterial(secret);
  final iv = ivOverride ?? _bytes(12);
  final id = msgIdOverride ?? relayMessageId();
  if (iv.length != 12 || !RegExp(r'^[a-f0-9]{12}$').hasMatch(id)) {
    throw ArgumentError('Invalid nonce or message id');
  }
  final box = await AesGcm.with256bits().encrypt(
    gzip.encode(utf8.encode(jsonEncode(envelope))),
    secretKey: SecretKey(material.aesKey),
    nonce: iv,
    aad: _aad(direction),
  );
  final blob = base64Url.encode([...iv, ...box.cipherText, ...box.mac.bytes]).replaceAll('=', '');
  final total = (blob.length / _chunkSize).ceil();
  if (total > _maxParts) throw const FormatException('日程数据超过 32 个分片');
  return [
    for (var i = 0; i < total; i++)
      'qs2.$id.${i + 1}.$total.${blob.substring(i * _chunkSize, min(blob.length, (i + 1) * _chunkSize))}',
  ];
}

class QingsongChunkAssembler {
  QingsongChunkAssembler({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;
  final DateTime Function() _clock;
  final _pending = <String, ({DateTime expires, List<String?> parts})>{};
  static final _pattern = RegExp(
    r'^qs2\.([0-9a-f]{12})\.([1-9]\d?)\.([1-9]\d?)\.([A-Za-z0-9_-]{1,2400}={0,2})$',
  );

  String? add(String frame) {
    final now = _clock();
    _pending.removeWhere((_, value) => !value.expires.isAfter(now));
    final match = _pattern.firstMatch(frame);
    if (match == null) return null;
    final id = match[1]!;
    final index = int.parse(match[2]!) - 1;
    final total = int.parse(match[3]!);
    if (total > _maxParts || index >= total) return null;
    if (_pending.length >= 64 && !_pending.containsKey(id)) _pending.remove(_pending.keys.first);
    final parts = _pending
        .putIfAbsent(
          id,
          () => (
            expires: now.add(const Duration(minutes: 5)),
            parts: List<String?>.filled(total, null),
          ),
        )
        .parts;
    if (parts.length != total) return null;
    parts[index] = match[4];
    if (parts.contains(null)) return null;
    _pending.remove(id);
    return parts.join();
  }
}

Future<Map<String, dynamic>?> decryptRelayBlob(
  String blobB64, {
  required String secret,
  required String direction,
}) async {
  try {
    final bytes = base64Url.decode(base64Url.normalize(blobB64));
    if (bytes.length <= 28) return null;
    final box = SecretBox(
      bytes.sublist(12, bytes.length - 16),
      nonce: bytes.sublist(0, 12),
      mac: Mac(bytes.sublist(bytes.length - 16)),
    );
    final compressed = await AesGcm.with256bits().decrypt(
      box,
      secretKey: SecretKey((await deriveRelayMaterial(secret)).aesKey),
      aad: _aad(direction),
    );
    final decoded = jsonDecode(utf8.decode(gzip.decode(compressed)));
    return decoded is Map<String, dynamic> && decoded['v'] == 2 ? decoded : null;
  } catch (_) {
    return null;
  }
}

class QingsongPairingPayload {
  const QingsongPairingPayload(this.secret, this.relayUrl, this.lanAddress, this.lanToken);
  final String secret;
  final String relayUrl;
  final String? lanAddress;
  final String? lanToken;
}

bool validRelaySecret(String value) => RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(value);

String? normalizeRelayUrl(String value) {
  final url = value.trim().replaceFirst(RegExp(r'/+$'), '');
  final u = Uri.tryParse(url);
  if (u == null ||
      !['http', 'https'].contains(u.scheme) ||
      u.host.isEmpty ||
      u.port < 1 ||
      u.port > 65535 ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      RegExp(r'[\s\\%]').hasMatch(u.host)) {
    return null;
  }
  return url;
}

QingsongPairingPayload? parseQingsongPairingInput(String raw) {
  try {
    final uri = Uri.parse(raw.trim());
    if (uri.scheme != 'qingsong' ||
        uri.authority != 'pair' ||
        uri.path.isNotEmpty ||
        uri.hasFragment ||
        uri.queryParametersAll.values.any((v) => v.length != 1)) {
      return null;
    }
    final fields = uri.queryParameters;
    final secret = fields['s'] ?? '';
    final url = normalizeRelayUrl(fields['r'] ?? defaultRelayUrl);
    if (fields['v'] != '2' || !validRelaySecret(secret) || url == null) return null;
    final token = fields['t']?.toUpperCase();
    if (token != null && !RegExp(r'^[A-Z0-9]{8}$').hasMatch(token)) return null;
    final lan = fields['lan'];
    if (lan != null) {
      final address = Uri.parse('http://$lan');
      if (!address.hasPort ||
          address.port < 1 ||
          address.port > 65535 ||
          InternetAddress.tryParse(address.host) == null ||
          address.userInfo.isNotEmpty ||
          address.path.isNotEmpty ||
          address.hasQuery ||
          address.hasFragment) {
        return null;
      }
    }
    return QingsongPairingPayload(secret, url, lan, token);
  } catch (_) {
    return null;
  }
}
