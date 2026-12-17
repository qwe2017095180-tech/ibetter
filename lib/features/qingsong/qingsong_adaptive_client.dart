import '../../domain/models/agenda_item.dart';
import '../../domain/models/qingsong_notice.dart';
import 'qingsong_client.dart';
import 'qingsong_config.dart';
import 'qingsong_relay_client.dart';

class QingsongAdaptiveClient implements QingsongRelayExtensions {
  QingsongAdaptiveClient(QingsongConfig config, {QingsongApi? lan, QingsongRelayClient? relay})
    : _lan = config.useLan
          ? lan ??
                QingsongClient(
                  baseUri: config.baseUri!,
                  token: config.token,
                  timeout: const Duration(seconds: 2),
                )
          : null,
      _relay = config.useRelay
          ? relay ?? QingsongRelayClient(secret: config.relaySecret, relayUrl: config.relayUrl)
          : null;

  final QingsongApi? _lan;
  final QingsongRelayClient? _relay;
  @override
  String lastTransport = '';
  QingsongRelayClient get _requiredRelay =>
      _relay ?? (throw const QingsongException('请先启用并配置跨网加密通道'));

  Future<T> _route<T>(Future<T> Function(QingsongApi) call) async {
    final lan = _lan;
    if (lan != null) {
      try {
        final result = await call(lan);
        lastTransport = lanTransport;
        return result;
      } on Exception {
        if (_relay == null) rethrow;
      }
    }
    final result = await call(_requiredRelay);
    lastTransport = _requiredRelay.lastTransport;
    return result;
  }

  @override
  Future<RelaySnapshot> syncAll({
    List<AgendaItem> createItems = const [],
    List<StatusChange> statusChanges = const [],
  }) => _route((api) async {
    if (api is QingsongRelayExtensions) {
      return api.syncAll(createItems: createItems, statusChanges: statusChanges);
    }
    // The v1 bridge deduplicates creates by clientId if a response was lost.
    final created = createItems.isEmpty ? <String, String>{} : await api.createItems(createItems);
    for (final change in statusChanges) {
      try {
        await api.setStatus(change.id, done: change.status == 'done');
      } on QingsongException catch (e) {
        if (!e.isNotFound) rethrow;
      }
    }
    return RelaySnapshot(notices: await api.fetchNotices(), createdMap: created);
  });

  @override
  Future<QingsongPing> ping() => _route((api) => api.ping());
  @override
  Future<List<QingsongNotice>> fetchNotices() => _route((api) => api.fetchNotices());
  @override
  Future<Map<String, String>> createItems(List<AgendaItem> items) =>
      _route((api) => api.createItems(items));
  @override
  Future<void> setStatus(String remoteId, {required bool done}) =>
      _route((api) => api.setStatus(remoteId, done: done));
  @override
  Future<QingsongNotice?> setNoticeStatus(String remoteId, String status) =>
      _route((api) => api.setNoticeStatus(remoteId, status));
  @override
  Future<String> triggerRemoteOrganize({String? extractStrength}) =>
      _requiredRelay.triggerRemoteOrganize(extractStrength: extractStrength);
}
