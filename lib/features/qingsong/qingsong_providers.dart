import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/platform/native_bridge.dart';
import '../../core/providers.dart';
import '../../domain/models/agenda_item.dart';
import '../../domain/models/qingsong_notice.dart';
import '../../domain/services/agenda_sync_rules.dart';
import '../../domain/services/multi_device_merge.dart';
import '../reminders/local_notification_service.dart';
import '../reminders/notification_service.dart';
import 'qingsong_adaptive_client.dart';
import 'qingsong_client.dart';
import 'qingsong_config.dart';
import 'qingsong_notice_cache.dart';
import 'qingsong_relay_client.dart';
import 'qingsong_relay_crypto.dart';
import 'qingsong_sync_service.dart';

final qingsongConfigStoreProvider = Provider<QingsongConfigStore>(
  (ref) => FileQingsongConfigStore(),
);

final qingsongNoticeCacheStoreProvider = Provider<QingsongNoticeCacheStore>(
  (ref) => FileQingsongNoticeCacheStore(),
);

/// 供测试注入假客户端。
typedef QingsongApiFactory = QingsongApi Function(Uri baseUri, String token);

final qingsongApiFactoryProvider = Provider<QingsongApiFactory>(
  (ref) =>
      (baseUri, token) =>
          QingsongClient(baseUri: baseUri, token: token, timeout: const Duration(seconds: 2)),
);

QingsongApi _client(Ref ref, QingsongConfig c) {
  final lan = c.useLan ? ref.read(qingsongApiFactoryProvider)(c.baseUri!, c.token) : null;
  if (!c.useRelay && lan != null) return lan;
  return QingsongAdaptiveClient(c, lan: lan);
}

/// Keep local-only reminders out of the PC cache. A linked row without a cached
/// notice may have been hidden on this phone, so never resurrect it here.
List<QingsongNotice> mergeReminderNotices(
  List<QingsongNotice> cached,
  List<AgendaItem> localItems,
) {
  final merged = {for (final n in cached) if (!n.isLocalOnly) n.id: n};
  for (final item in localItems) {
    final remoteId = item.remoteId;
    if (item.isHidden) {
      if (remoteId != null) merged.remove(remoteId);
      continue;
    }
    final valid = parseDeadline(item.date)?.date == item.date &&
        (item.minutesOfDay == null || (item.minutesOfDay! >= 0 && item.minutesOfDay! < 1440));
    if (remoteId != null) {
      final notice = merged[remoteId];
      if (notice == null || notice.isSkipped) continue;
      // Undated PC tasks use their creation date for display only.
      merged[remoteId] = notice.copyWith(
        title: item.title,
        deadline: notice.deadline == null ? null : item.deadline,
        clearDeadline: !valid,
        status: item.isDone ? 'done' : (item.dirty && notice.isDone ? 'todo' : notice.status),
      );
    } else if (!item.isDone && valid) {
      final id = 'local:${item.id}';
      merged[id] = QingsongNotice(
        id: id,
        title: item.title,
        summary: item.note,
        detail: item.note,
        category: item.category,
        deadline: item.deadline,
        status: 'todo',
      );
    }
  }
  return merged.values.toList(growable: false);
}

Map<String, String> activeDeadlineMap(List<QingsongNotice> notices, {required bool enabled}) {
  if (!enabled) return const {};
  return {
    for (final n in notices)
      if (!n.isArchived && n.deadline != null && n.deadline!.trim().isNotEmpty)
        n.id: n.deadline!.trim(),
  };
}

Future<void> resyncAllAgendaDeadlines(Ref ref) =>
    ref.read(qingsongNoticesProvider.notifier).resyncDeadlines();

Future<void> _deadlines(Ref ref, List<QingsongNotice> notices, QingsongConfig c) async {
  try {
    final localItems = await ref.read(agendaRepositoryProvider).getAll();
    final merged = mergeReminderNotices(notices, localItems);
    await ref
        .read(notificationServiceProvider)
        .syncQingsongDeadlines(
          merged,
          enabled: c.deadlineReminderEnabled,
          reminderMinutes: c.deadlineReminderMinutes,
        );
    await ref
        .read(nativeBridgeProvider)
        .syncNativeDeadlineState(
          enabled: c.deadlineReminderEnabled,
          reminderMinutes: c.deadlineReminderMinutes,
          scheduledDeadlines: activeDeadlineMap(merged, enabled: c.deadlineReminderEnabled),
          // A delayed native snapshot must not reinstate an alarm for an
          // offline edit, completion or deletion still waiting for the PC.
          locallyOverriddenIds: {
            ...c.hiddenNoticeIds,
            ...c.pendingDeleteIds,
            for (final edit in c.pendingNoticeEdits) edit.id,
            for (final item in localItems)
              if ((item.dirty || item.isHidden) && item.remoteId != null) item.remoteId!,
          }.toList(),
        );
  } catch (_) {
    // Missing notification permissions or a platform plugin must not undo a sync.
  }
}

/// Watches all visible local/synced agenda items across every date for the board view.
final allVisibleAgendaProvider = StreamProvider<List<AgendaItem>>(
  (ref) => ref.watch(agendaRepositoryProvider).watchAllVisible(),
);

class QingsongConfigNotifier extends AsyncNotifier<QingsongConfig> {
  @override
  Future<QingsongConfig> build() => ref.watch(qingsongConfigStoreProvider).load();

  Future<void> _writes = Future.value();

  Future<void> _update(QingsongConfig Function(QingsongConfig current) fn) async {
    final current = state.asData?.value ?? await ref.read(qingsongConfigStoreProvider).load();
    final updated = fn(current);
    state = AsyncData(updated);
    final store = ref.read(qingsongConfigStoreProvider);
    _writes = _writes.then((_) => store.save(updated));
    await _writes;
  }

  Future<void> queueEdit(QingsongNotice edit)=>_update((c)=>c.copyWith(
    pendingNoticeEdits:[for(final n in c.pendingNoticeEdits)if(n.id!=edit.id)n,edit],
  ));

  Future<void> hide(String id, {required bool deleteRemote}) {
    final nowMs = ref.read(nowProvider)().millisecondsSinceEpoch;
    return _update(
      (c) => c.copyWith(
        hiddenNoticeIds: {...c.hiddenNoticeIds, id}.toList(),
        pendingDeleteIds: deleteRemote ? {...c.pendingDeleteIds, id}.toList() : null,
        pendingNoticeEdits: deleteRemote
            ? c.pendingNoticeEdits.where((n) => n.id != id).toList()
            : null,
        syncTombstones: deleteRemote
            ? mergeTombstones(
                c.syncTombstones,
                [SyncTombstone(id: id, deletedAt: nowMs)],
                nowMs,
              )
            : null,
      ),
    );
  }

  Future<void> acknowledge(List<QingsongNotice> sent,List<String> deleted) async{
    if(sent.isEmpty && deleted.isEmpty)return;
    await _update((c)=>c.copyWith(
      // The immutable instances identify exact revisions, even for two saves in one millisecond.
      pendingNoticeEdits:c.pendingNoticeEdits.where((n)=>!sent.contains(n)).toList(),
      pendingDeleteIds:c.pendingDeleteIds.where((id)=>!deleted.contains(id)).toList(),
    ));
  }

  Future<void> configureNative(QingsongConfig c) =>
      ref.read(nativeBridgeProvider).configureQingsongBackground({
        'relayUrl': normalizeRelayUrl(c.relayUrl) ?? defaultRelayUrl,
        'relaySecret': c.useRelay ? c.relaySecret.trim() : '',
        'backgroundSyncEnabled': c.useRelay && c.backgroundSyncEnabled,
        'realtimeEnabled': c.useRelay && c.realtimeForegroundService,
        'pushAlertEnabled': c.pushAlertEnabled,
        'deadlineReminderEnabled': c.deadlineReminderEnabled,
        'deadlineReminderMinutes': c.deadlineReminderMinutes,
        'lastSnapshotAt': c.lastSnapshotAt,
        'lastEventId': c.lastRelayEventId,
        'notifiedPushIds': c.notifiedPushIds,
      });

  Future<void> change(QingsongConfig Function(QingsongConfig) fn) async {
    final before = await future;
    await _update(fn);
    final current = await future;
    await configureNative(current);
    if (before.deadlineReminderEnabled != current.deadlineReminderEnabled ||
        before.deadlineReminderMinutes != current.deadlineReminderMinutes) {
      await resyncAllAgendaDeadlines(ref);
    }
  }

  Future<void> pair(QingsongPairingPayload payload) => change(
    (c) => c.copyWith(
      relayUrl: payload.relayUrl,
      relaySecret: payload.secret,
      address: payload.lanAddress ?? '',
      token: payload.lanToken ?? '',
      connectionMode: 'auto',
      realtimeForegroundService: c.hasRelayConfig ? c.realtimeForegroundService : true,
      clientDeviceId: c.clientDeviceId.isEmpty ? generateClientDeviceId() : c.clientDeviceId,
      clearLastSyncAt: true,
    ),
  );

  Future<QingsongConfig> ensureClientDeviceId() async {
    final current = await future;
    if (current.clientDeviceId.isNotEmpty) return current;
    await _update(
      (c) => c.clientDeviceId.isEmpty ? c.copyWith(clientDeviceId: generateClientDeviceId()) : c,
    );
    return future;
  }

  Future<void> recordTransport(String transport) =>
      _update((c) => c.copyWith(lastTransport: transport));

  Future<void> recordSnapshot(
    SyncResult result,
    String transport,
    int now,
    List<String> notified, {
    bool preserveCursor = false,
  }) => _update((c) {
    final candidateSnapshotAt = result.serverTime > 0 ? result.serverTime : now;
    final nextSnapshotAt = candidateSnapshotAt > c.lastSnapshotAt
        ? candidateSnapshotAt
        : c.lastSnapshotAt;
    final nextEventId = result.lastEventId.isNotEmpty &&
            (!preserveCursor || c.lastRelayEventId.isEmpty)
        ? result.lastEventId
        : null;
    return c.copyWith(
      lastSyncAt: now,
      lastTransport: transport,
      lastSnapshotAt: nextSnapshotAt,
      lastRelayEventId: nextEventId,
      notifiedPushIds: [...c.notifiedPushIds, ...notified],
      syncTombstones: result.mergedTombstones,
    );
  });

  Future<void> rememberPushIds(List<String> ids, {String? cursor}) async {
    await _update(
      (c) => c.copyWith(notifiedPushIds: [...c.notifiedPushIds, ...ids], lastRelayEventId: cursor),
    );
  }

  Future<void> setAddress(String address) => _update((c) => c.copyWith(address: address.trim()));

  Future<void> setToken(String token) =>
      _update((c) => c.copyWith(token: token.trim().toUpperCase()));

  Future<void> setAutoSync(bool enabled) => _update((c) => c.copyWith(autoSync: enabled));

  Future<void> recordSyncSuccess(int timestampMs) =>
      _update((c) => c.copyWith(lastSyncAt: timestampMs));

  Future<void> clearConnection() => change(
    (c) => c.copyWith(
      address: '',
      token: '',
      relaySecret: '',
      lastTransport: '',
      clearLastSyncAt: true,
    ),
  );
}

final qingsongConfigProvider = AsyncNotifierProvider<QingsongConfigNotifier, QingsongConfig>(
  QingsongConfigNotifier.new,
);

/// Cached PC notices controller powering the offline-capable "全部日程" board.
class QingsongNoticesNotifier extends AsyncNotifier<List<QingsongNotice>> {
  @override
  Future<List<QingsongNotice>> build() => ref.watch(qingsongNoticeCacheStoreProvider).load();

  Future<void> resyncDeadlines({bool requestPermission = false}) async {
    final config = await ref.read(qingsongConfigProvider.future);
    await _deadlines(ref, await future, config);
    if (!requestPermission || !ref.mounted) return;
    if (!config.deadlineReminderEnabled) return;
    try {
      // The plugin checks for an existing grant before showing an OS prompt.
      await ref.read(notificationServiceProvider).requestPermission();
    } catch (_) {
      // The local save is independent of OS notification support.
    }
  }

  Future<void> replaceFromSync(List<QingsongNotice> notices) async {
    final copy = List<QingsongNotice>.unmodifiable(notices);
    state = AsyncData(copy);
    await ref.read(qingsongNoticeCacheStoreProvider).save(copy);
  }

  Future<AgendaItem?> _linked(QingsongNotice notice) async {
    final repo=ref.read(agendaRepositoryProvider);
    if(notice.isLocalOnly)return repo.getById(int.parse(notice.id.substring(6)));
    return (await repo.getAll()).where((i)=>i.remoteId==notice.id ||
      (notice.externalId!=null && i.clientId==notice.externalId)).firstOrNull;
  }

  Future<void> edit(QingsongNotice notice,AgendaDraft draft,{bool clearDeadline=false})async{
    final repo=ref.read(agendaRepositoryProvider);
    final item=await _linked(notice);
    final id=item?.remoteId??notice.id;
    final remote=!notice.isLocalOnly || item?.isLinked==true;
    final cache=await future;
    final base=cache.where((n)=>n.id==id).firstOrNull??notice;
    final time=draft.minutesOfDay;
    final summary = draft.note.length <= 40 ? draft.note : draft.note.substring(0, 40);
    final updated=base.copyWith(title:draft.title,summary:summary,detail:draft.note,category:draft.category,
      deadline:time==null?draft.date:'${draft.date} ${formatMinutesOfDay(time)}',
      clearDeadline:clearDeadline,updatedAt:ref.read(nowProvider)().millisecondsSinceEpoch);
    if(remote){
      await ref.read(qingsongConfigProvider.future);
      await ref.read(qingsongConfigProvider.notifier).queueEdit(updated);
      await _replaceItem(updated);
    }
    if(item!=null){
      await repo.updateContent(item.id,title:draft.title,date:draft.date,minutesOfDay:clearDeadline?null:time,
        note:draft.note,category:draft.category);
    }else if(remote){
      final entry=mapNoticeToAgenda(updated);
      if(entry!=null)await repo.applyMergePlan(MergePlan(inserts:[entry]));
    }
    await resyncDeadlines();
  }

  Future<void> remove(QingsongNotice notice,{required bool deleteRemote})async{
    final item=await _linked(notice);
    if(!notice.isLocalOnly){
      await ref.read(qingsongConfigProvider.future);
      await ref.read(qingsongConfigProvider.notifier).hide(notice.id,deleteRemote:deleteRemote);
      await replaceFromSync((await future).where((n)=>n.id!=notice.id).toList());
    }
    if(item!=null)await ref.read(agendaRepositoryProvider).delete(item.id);
    await resyncDeadlines();
  }

  Future<void> reflectCompletion(String remoteId, bool done) async {
    final notices = await future;
    final notice = notices.where((n) => n.id == remoteId).firstOrNull;
    if (notice == null) return resyncDeadlines();
    final updated=notice.copyWith(status: done ? 'done' : 'todo',updatedAt:ref.read(nowProvider)().millisecondsSinceEpoch);
    if((await ref.read(qingsongConfigProvider.future)).pendingNoticeEdits.any((n)=>n.id==remoteId)){
      await ref.read(qingsongConfigProvider.notifier).queueEdit(updated);
    }
    await _replaceItem(updated);
    await resyncDeadlines();
  }

  Future<void> _replaceItem(QingsongNotice updated) async {
    final current = state.asData?.value ?? await future;
    final next = [for (final n in current) n.id == updated.id ? updated : n, if(!current.any((n)=>n.id==updated.id))updated];
    final frozen = List<QingsongNotice>.unmodifiable(next);
    state = AsyncData(frozen);
    await ref.read(qingsongNoticeCacheStoreProvider).save(frozen);
  }

  /// Updates status (`new` | `todo` | `done` | `skip`) on a local or remote board notice.
  /// Returns an optional user-facing status hint if remote sync was deferred or unsupported.
  Future<String?> updateNoticeStatus(QingsongNotice notice, String nextStatus) async {
    final repo = ref.read(agendaRepositoryProvider);

    if (notice.isLocalOnly) {
      final localId = int.tryParse(notice.id.substring(6));
      if (localId != null) {
        await repo.setDone(localId, nextStatus == 'done' || nextStatus == 'skip');
        await resyncDeadlines();
      }
      return null;
    }

    final nowMs = ref.read(nowProvider)().millisecondsSinceEpoch;
    final isArchiving = nextStatus == 'done' || nextStatus == 'skip';
    final optimistic = notice.copyWith(
      status: nextStatus,
      updatedAt: nowMs,
      archivedAt: isArchiving ? nowMs : null,
      clearArchivedAt: !isArchiving,
    );
    await _replaceItem(optimistic);

    AgendaItem? linkedLocal;
    if (nextStatus == 'done' || nextStatus == 'todo') {
      final allLocal = await repo.getAll();
      for (final item in allLocal) {
        final matchRemote = item.remoteId == notice.id;
        final matchExternal = notice.externalId != null && item.clientId == notice.externalId;
        if (matchRemote || matchExternal) {
          linkedLocal = item;
          await repo.setDone(item.id, nextStatus == 'done');
          break;
        }
      }
    }

    final config = await ref.read(qingsongConfigProvider.future);
    await _deadlines(ref, await future, config);
    if (!config.useLan && !config.useRelay) {
      return '已在本地更新，连上电脑同步后生效';
    }

    if(config.pendingNoticeEdits.any((n)=>n.id==notice.id) || linkedLocal?.dirty==true){
      await ref.read(qingsongConfigProvider.notifier).queueEdit(optimistic);
      final result=await ref.read(qingsongSyncProvider.notifier).sync(silent:true);
      return result.ok && result.result!.warnings.isEmpty?null:result.message;
    }
    final revision=linkedLocal==null?null:await repo.getById(linkedLocal.id);
    final api = _client(ref, config);
    try {
      final serverNotice = await api.setNoticeStatus(notice.id, nextStatus);
      if (serverNotice != null && (await future).contains(optimistic)) {
        await _replaceItem(serverNotice);
      }
      if (revision != null && (await ref.read(qingsongConfigProvider.future)).pendingNoticeEdits.every((n)=>n.id!=notice.id)) {
        await repo.markSynced(revision.id,expectedUpdatedAt:revision.updatedAt);
      }
      return null;
    } on QingsongException catch (e) {
      if (e.statusCode == 400) {
        return '已在手机端更新（电脑端暂仅同步待办/完成状态）';
      }
      if (e.isNotFound) {
        return '已在手机端更新（电脑端未找到该条卡片）';
      }
      return '已在本地更新：${e.message}';
    } catch (_) {
      return '已在本地更新，连上电脑同步后生效';
    }
  }

  /// Permanently deletes a local-only board item (`local:<id>`).
  Future<void> deleteLocalNotice(QingsongNotice notice) async {
    if (!notice.isLocalOnly) return;
    final localId = int.tryParse(notice.id.substring(6));
    if (localId != null) {
      await ref.read(agendaRepositoryProvider).delete(localId);
      await resyncDeadlines();
    }
  }
}

final qingsongNoticesProvider =
    AsyncNotifierProvider<QingsongNoticesNotifier, List<QingsongNotice>>(
      QingsongNoticesNotifier.new,
    );

/// 同步运行态（用于 UI 展示进度与最近结果）。
class QingsongSyncState {
  const QingsongSyncState({this.syncing = false, this.lastSummary, this.lastError});

  final bool syncing;
  final String? lastSummary;
  final String? lastError;

  QingsongSyncState copyWith({
    bool? syncing,
    String? lastSummary,
    bool clearLastSummary = false,
    String? lastError,
    bool clearLastError = false,
  }) {
    return QingsongSyncState(
      syncing: syncing ?? this.syncing,
      lastSummary: clearLastSummary ? null : (lastSummary ?? this.lastSummary),
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }
}

class QingsongSyncOutcome {
  const QingsongSyncOutcome({required this.ok, required this.message, this.result});

  final bool ok;
  final String message;
  final SyncResult? result;
}

class QingsongSyncController extends Notifier<QingsongSyncState> {
  @override
  QingsongSyncState build() => const QingsongSyncState();

  Future<QingsongSyncOutcome> testConnection() async {
    final c = await ref.read(qingsongConfigProvider.future);
    if (!c.useLan && !c.useRelay) {
      return const QingsongSyncOutcome(ok: false, message: '请先配置所选连接方式');
    }
    final api = _client(ref, c);
    try {
      final ping = await api.ping();
      final transport = api is QingsongRelayExtensions ? api.lastTransport : lanTransport;
      await ref.read(qingsongConfigProvider.notifier).recordTransport(transport);
      return QingsongSyncOutcome(
        ok: true,
        message: transport == mailboxTransport
            ? '加密通道正常，电脑当前离线，已读取缓存日程'
            : '已连上轻松日程 v${ping.version}',
      );
    } catch (e) {
      return QingsongSyncOutcome(
        ok: false,
        message: e is QingsongException ? e.message : '测试连接失败，请检查网络',
      );
    }
  }

  Future<String> triggerRemoteOrganize() async {
    try {
      final c = await ref.read(qingsongConfigProvider.future);
      return await QingsongAdaptiveClient(c).triggerRemoteOrganize();
    } catch (e) {
      return e is QingsongException ? e.message : '远程整理失败，请检查网络';
    }
  }

  // Serialize SSE, background imports and explicit syncs so a stale response
  // cannot overwrite a newer snapshot while SQLite is still being updated.
  Future<void> _tail = Future.value();
  Future<T> _enqueue<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  QingsongSyncService _service(QingsongApi api) => QingsongSyncService(
    api: api,
    repository: ref.read(agendaRepositoryProvider),
    cachedNotices: ref.read(qingsongNoticesProvider).asData?.value ?? const [],
    readConfig: () => ref.read(qingsongConfigProvider).requireValue,
    acknowledge: ref.read(qingsongConfigProvider.notifier).acknowledge,
    nowMs: () => ref.read(nowProvider)().millisecondsSinceEpoch,
  );

  static const _staleCatchUpWindowMs = 10 * 60 * 1000;
  static const _realEpochThresholdMs = 1000000000000;

  Future<void> importBackground() async {
    final c = await ref.read(qingsongConfigProvider.future);
    if (!c.useRelay) return;
    final cache = await ref.read(nativeBridgeProvider).readBackgroundNoticesCache();
    if (cache == null || !ref.mounted) return;
    final ids = cache['notifiedPushIds'];
    if (ids is List && ids.isNotEmpty) {
      await ref
          .read(qingsongConfigProvider.notifier)
          .rememberPushIds(ids.whereType<String>().toList());
    }
    final snapshot = RelaySnapshot.parse(cache, eventId: cache['lastEventId']?.toString() ?? '');
    if (snapshot != null) await receive(snapshot, c, background: true);
  }

  Future<void> catchUpMailbox() async {
    final c = await ref.read(qingsongConfigProvider.future);
    if (!c.useRelay) return;
    final client = QingsongRelayClient(
      secret: c.relaySecret,
      relayUrl: c.relayUrl,
      timeout: const Duration(seconds: 6),
    );
    final snapshot = await client.fetchMailboxSnapshots(
      since: c.lastRelayEventId.isEmpty ? '12h' : c.lastRelayEventId,
    );
    if (!ref.mounted) return;
    if (snapshot.hasSnapshot) {
      await receive(snapshot, c, catchUp: true);
    } else if (snapshot.lastEventId.isNotEmpty && snapshot.lastEventId != c.lastRelayEventId) {
      await ref
          .read(qingsongConfigProvider.notifier)
          .rememberPushIds(const [], cursor: snapshot.lastEventId);
    }
  }

  Future<void> receive(
    RelaySnapshot snapshot,
    QingsongConfig source, {
    bool background = false,
    bool catchUp = false,
  }) => _enqueue(() async {
    if (!ref.mounted) return;
    final c = await ref.read(qingsongConfigProvider.future);
    if (!c.useRelay || c.relaySecret != source.relaySecret || c.relayUrl != source.relayUrl) {
      return;
    }
    final isCatchUp = catchUp || snapshot.fromOfflineMailbox;
    if (!snapshot.isMergeMode && snapshot.serverTime <= c.lastSnapshotAt && c.lastSnapshotAt != 0) {
      final ids = await _alerts(c, snapshot.pushAlerts, catchUp: isCatchUp);
      final nextCursor =
          (!background || c.lastRelayEventId.isEmpty) && snapshot.lastEventId.isNotEmpty
          ? snapshot.lastEventId
          : null;
      if (ids.isNotEmpty || nextCursor != null) {
        await ref
            .read(qingsongConfigProvider.notifier)
            .rememberPushIds(ids, cursor: nextCursor);
      }
      return;
    }
    await ref.read(qingsongNoticesProvider.future);
    final preserveCursor =
        background && c.lastRelayEventId.isNotEmpty && snapshot.serverTime <= c.lastSnapshotAt;
    final result = await _service(_client(ref, c)).merge(snapshot);
    await _finish(
      result,
      background ? mailboxTransport : relayTransport,
      catchUp: isCatchUp,
      preserveCursor: preserveCursor,
    );
  });

  Future<List<String>> _alerts(
    QingsongConfig c,
    List<QingsongPushAlert> alerts, {
    bool catchUp = false,
  }) async {
    if (!c.pushAlertEnabled || alerts.isEmpty) return const [];
    final sent = <String>[];
    final seenInBatch = <String>{};
    final claimed = <QingsongPushAlert>[];
    for (final alert in alerts) {
      if (c.notifiedPushIds.contains(alert.id) || !seenInBatch.add(alert.id)) {
        continue;
      }
      if (!await ref.read(nativeBridgeProvider).claimQingsongPush(alert.id, c.relaySecret)) {
        sent.add(alert.id);
        continue;
      }
      claimed.add(alert);
    }
    if (claimed.isEmpty) return sent;

    final nowMs = ref.read(nowProvider)().millisecondsSinceEpoch;
    final deliverable = <QingsongPushAlert>[
      for (final alert in claimed)
        if (!catchUp ||
            alert.timestamp == null ||
            alert.timestamp! < _realEpochThresholdMs ||
            nowMs - alert.timestamp! <= _staleCatchUpWindowMs)
          alert,
    ];
    final notifyTarget = deliverable.isEmpty ? null : deliverable.last;
    for (final alert in claimed) {
      if (identical(alert, notifyTarget)) {
        try {
          await ref
              .read(notificationServiceProvider)
              .showQingsongPushNotification(
                id: 71000000 + agendaNotificationHash(alert.id) % 1000000,
                title: alert.title,
                body: alert.body,
                payload: 'qingsong:${alert.noticeId ?? ''}',
              );
          sent.add(alert.id);
        } catch (_) {
          // Platform notifications are optional.
        }
      } else {
        sent.add(alert.id);
      }
    }
    return sent;
  }

  Future<void> _finish(
    SyncResult result,
    String transport, {
    bool catchUp = false,
    bool preserveCursor = false,
  }) async {
    await ref.read(qingsongNoticesProvider.future);
    await ref.read(qingsongNoticesProvider.notifier).replaceFromSync(result.fetchedNotices);
    final c = await ref.read(qingsongConfigProvider.future);
    final sent = await _alerts(c, result.pushAlerts, catchUp: catchUp || result.fromOfflineMailbox);
    await resyncAllAgendaDeadlines(ref);
    final now = ref.read(nowProvider)().millisecondsSinceEpoch;
    await ref
        .read(qingsongConfigProvider.notifier)
        .recordSnapshot(result, transport, now, sent, preserveCursor: preserveCursor);
    unawaited(ref.read(nativeBridgeProvider).refreshQingsongWidget());
  }

  Future<QingsongSyncOutcome> sync({bool silent = false}) => _enqueue(() async {
    var config = await ref.read(qingsongConfigProvider.future);
    if (!config.useLan && !config.useRelay) {
      return const QingsongSyncOutcome(ok: false, message: '尚未配置轻松日程连接');
    }
    if (silent && !config.autoSync) {
      return const QingsongSyncOutcome(ok: false, message: '已关闭自动同步');
    }
    config = await ref.read(qingsongConfigProvider.notifier).ensureClientDeviceId();
    state = state.copyWith(syncing: true, clearLastError: true);
    try {
      final api = _client(ref, config);
      await ref.read(qingsongNoticesProvider.future);
      final result = await _service(api).sync(lastSnapshotAt: config.lastSnapshotAt);
      final transport = api is QingsongRelayExtensions ? api.lastTransport : lanTransport;
      await _finish(result, transport);
      final prefix = result.fromOfflineMailbox ? '电脑离线，已读取加密信箱' : '同步完成';
      final message =
          '$prefix：${result.summary}${result.warnings.isEmpty ? '' : '（${result.warnings.first}）'}';
      state = state.copyWith(syncing: false, lastSummary: result.summary, clearLastError: true);
      return QingsongSyncOutcome(ok: true, message: message, result: result);
    } catch (e) {
      final message = e is QingsongException ? e.message : '同步失败，请检查网络并重试';
      state = state.copyWith(syncing: false, lastError: message);
      return QingsongSyncOutcome(ok: false, message: message);
    }
  });
}

final qingsongSyncProvider = NotifierProvider<QingsongSyncController, QingsongSyncState>(
  QingsongSyncController.new,
);
