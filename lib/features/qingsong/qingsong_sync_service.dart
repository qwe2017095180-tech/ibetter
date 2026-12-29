/// 轻松日程双向同步：先推后拉（docs/QINGSONG_INTEGRATION.md §5）。不依赖 Flutter。
library;

import '../../data/repositories/repositories.dart';
import '../../domain/models/qingsong_notice.dart';
import '../../domain/services/agenda_sync_rules.dart';
import '../../domain/services/multi_device_merge.dart';
import 'qingsong_client.dart';
import 'qingsong_adaptive_client.dart';
import 'qingsong_config.dart';
import 'qingsong_notice_cache.dart';
import 'qingsong_relay_client.dart';

class SyncResult {
  const SyncResult({
    this.fromOfflineMailbox = false,
    this.pushAlerts = const [],
    this.lastEventId = '',
    this.serverTime = 0,
    this.uploaded = 0,
    this.statusPushed = 0,
    this.inserted = 0,
    this.updated = 0,
    this.removed = 0,
    this.warnings = const [],
    this.fetchedNotices = const [],
    this.mergedTombstones,
    this.isMergeMode = false,
  });

  final bool fromOfflineMailbox;
  final List<QingsongPushAlert> pushAlerts;
  final String lastEventId;
  final int serverTime;
  final int uploaded;
  final int statusPushed;
  final int inserted;
  final int updated;
  final int removed;

  /// 部分失败（不影响整体同步）的说明。
  final List<String> warnings;

  /// Full list of notices returned by `/bridge/v1/notices` in this sync pass.
  final List<QingsongNotice> fetchedNotices;

  /// 多端合并模式下的最新墓碑列表；非合并模式为 null。
  final List<SyncTombstone>? mergedTombstones;
  final bool isMergeMode;

  String get summary {
    final parts = <String>[
      if (uploaded > 0) '上传 $uploaded 条',
      if (statusPushed > 0) '同步修改 $statusPushed 条',
      if (inserted > 0) '新增 $inserted 条',
      if (updated > 0) '更新 $updated 条',
      if (removed > 0) '移除 $removed 条',
    ];
    return parts.isEmpty ? '已是最新' : parts.join('，');
  }
}

class QingsongSyncService {
  const QingsongSyncService({
    required this.api,
    required this.repository,
    this.noticeCacheStore,
    this.readConfig,
    this.acknowledge,
    this.cachedNotices = const [],
    this.nowMs,
  });

  final QingsongApi api;
  final AgendaRepository repository;
  final QingsongNoticeCacheStore? noticeCacheStore;
  final QingsongConfig Function()? readConfig;
  final Future<void> Function(List<QingsongNotice>, List<String>)? acknowledge;
  final List<QingsongNotice> cachedNotices;
  final int Function()? nowMs;

  static const _realEpochThresholdMs = 1000000000000;

  QingsongConfig get _config => readConfig?.call() ?? const QingsongConfig();

  int _resolveNowMs({int serverTime = 0, required Iterable<SyncTombstone> tombstones}) {
    if (nowMs != null) return nowMs!();
    var maxSynthetic = 0;
    var hasRealEpoch = serverTime >= _realEpochThresholdMs;
    if (serverTime > 0 && serverTime < _realEpochThresholdMs) {
      maxSynthetic = serverTime;
    }
    for (final t in tombstones) {
      if (t.deletedAt >= _realEpochThresholdMs) {
        hasRealEpoch = true;
      } else if (t.deletedAt > maxSynthetic) {
        maxSynthetic = t.deletedAt;
      }
    }
    if (!hasRealEpoch && maxSynthetic > 0) return maxSynthetic;
    return DateTime.now().millisecondsSinceEpoch;
  }

  Future<SyncResult> sync({int lastSnapshotAt = 0}) async {
    final client=api;
    final uploads=await repository.pendingUploads();
    final dirty=await repository.pendingDirtyItems();
    final config=_config;
    final deletes=config.pendingDeleteIds;
    final pending={for(final n in config.pendingNoticeEdits)n.id:n};
    final cached={for(final n in cachedNotices)n.id:n};
    final changes=<StatusChange>[];
    final patches=<String,NoticeUpdatePatch>{};
    for(final n in pending.values){
      patches[n.id]=NoticeUpdatePatch(id:n.id,title:n.title,deadline:n.deadline,clearDeadline:n.deadline==null,
        category:n.category,note:n.detail.isNotEmpty ? n.detail : n.summary,status:n.status,updatedAt:n.updatedAt);
    }
    for(final item in dirty){
      final id=item.remoteId!;
      if(deletes.contains(id))continue;
      final status=item.isDone?'done':'todo';
      final edit=pending[id];
      if(edit!=null){
        // The queued notice preserves an explicit null deadline and the original new/skip status.
        if(edit.isDone!=item.isDone) changes.add((id:id,status:status));
        continue;
      }
      final previous=cached[id]==null?null:mapNoticeToAgenda(cached[id]!);
      if(previous!=null && previous.title==item.title && previous.note==item.note &&
          previous.category==item.category && previous.date==item.date && previous.minutesOfDay==item.minutesOfDay){
        changes.add((id:id,status:status));
      }else{
        patches[id]=NoticeUpdatePatch(id:id,title:item.title,deadline:item.deadline,
          category:item.category,note:item.note,status:status,updatedAt:item.updatedAt);
      }
    }
    final edits=patches.values.toList();
    late final RelaySnapshot snapshot;
    if (client is QingsongRelayExtensions) {
      final hidden = {...config.hiddenNoticeIds, ...config.pendingDeleteIds};
      final relayNow = _resolveNowMs(tombstones: config.syncTombstones);
      final activeTombstones = pruneTombstones(config.syncTombstones, relayNow);
      final tombstoneMap = {for (final t in activeTombstones) t.id: t.deletedAt};
      final eligibleForRelay = <QingsongNotice>[
        for (final n in cachedNotices)
          if (!n.isLocalOnly &&
              !hidden.contains(n.id) &&
              (tombstoneMap[n.id] == null ||
                  tombstoneMap[n.id]! <
                      ((n.updatedAt != null && n.updatedAt! > 0)
                          ? n.updatedAt!
                          : (n.createdAt ?? 0))))
            n,
      ];
      final relayNotices = compactRelayNotices(eligibleForRelay);
      final enableMerge =
          relayNotices.isNotEmpty ||
          activeTombstones.isNotEmpty ||
          config.clientDeviceId.isNotEmpty;
      snapshot = await client.syncAll(
        createItems: uploads,
        statusChanges: changes,
        updateItems: edits,
        deleteIds: deletes,
        clientDeviceId: config.clientDeviceId.isEmpty ? null : config.clientDeviceId,
        relayNotices: enableMerge ? relayNotices : const [],
        tombstones: enableMerge ? activeTombstones : const [],
        mergeMode: enableMerge,
      );
    } else {
      snapshot = await syncLan(
        client,
        createItems: uploads,
        statusChanges: changes,
        updateItems: edits,
        deleteIds: deletes,
      );
    }
    if (snapshot.fromOfflineMailbox &&
        !snapshot.isMergeMode &&
        snapshot.serverTime < lastSnapshotAt) {
      throw const QingsongException('电脑离线，信箱快照早于本机日程，已保留本机数据');
    }
    final warnings=[...snapshot.warnings];
    var uploaded=0;
    var pushed=0;
    final completed=<String>{};
    if(!snapshot.fromOfflineMailbox){
      for(final item in uploads){
        final id=snapshot.createdMap[item.clientId];
        if(id==null){warnings.add('「${item.title}」没能同步到电脑');continue;}
        await repository.markUploaded(item.id,id,expectedUpdatedAt:item.updatedAt);
        uploaded++;
        if(item.isDone){
          try{
            await api.setStatus(id,done:true);
            await repository.markSynced(item.id,expectedUpdatedAt:item.updatedAt);
            completed.add(id);
          }on QingsongException{
            warnings.add('「${item.title}」完成状态待重试');
          }
        }
      }
      // A v2 PC may silently ignore new fields. Only acknowledge echoed values.
      final byId={for(final n in snapshot.notices)n.id:n};
      final confirmed={
        for(final p in edits) if(byId[p.id]!=null && p.matches(byId[p.id]!))p.id,
        for(final change in changes) if(byId[change.id]?.status==change.status && !patches.containsKey(change.id))change.id,
      };
      final removed=[for(final id in deletes)if(!byId.containsKey(id))id];
      if(confirmed.length<edits.length+changes.length || removed.length<deletes.length){
        warnings.insert(0,unsupportedEditMessage);
      }
      for(final item in dirty){
        if(confirmed.contains(item.remoteId) || removed.contains(item.remoteId)){
          await repository.markSynced(item.id,expectedUpdatedAt:item.updatedAt);
        }
      }
      pushed=confirmed.length+removed.length;
      await acknowledge?.call([for(final n in pending.values)if(confirmed.contains(n.id))n],removed);
    }
    return merge(snapshot,uploaded:uploaded,pushed:pushed,warnings:warnings,completed:completed);
  }

  Future<SyncResult> merge(
    RelaySnapshot snapshot, {
    int uploaded = 0,
    int pushed = 0,
    List<String> warnings = const [],
    Set<String> completed = const {},
  }) async {
    final local = await repository.getAll();
    final config = _config;
    final hidden = {...config.hiddenNoticeIds, ...config.pendingDeleteIds};
    final incomingNotices = [
      for (final n in snapshot.notices)
        completed.contains(n.id)
            ? n.copyWith(
                status: 'done',
                updatedAt: snapshot.isMergeMode
                    ? ((n.updatedAt != null && n.updatedAt! > 0)
                              ? n.updatedAt!
                              : (n.createdAt ?? 0)) +
                          1
                    : n.updatedAt,
              )
            : n,
    ];

    late final Map<String, QingsongNotice> merged;
    List<SyncTombstone>? mergedTombstones;
    if (snapshot.isMergeMode) {
      final mergeNow = _resolveNowMs(
        serverTime: snapshot.serverTime,
        tombstones: [...config.syncTombstones, ...snapshot.tombstones],
      );
      final localCache = [
        for (final n in cachedNotices)
          if (!n.isLocalOnly && !hidden.contains(n.id)) n,
      ];
      final state = mergeMultiDeviceState(
        localNotices: localCache,
        remoteNotices: incomingNotices,
        localTombstones: config.syncTombstones,
        remoteTombstones: snapshot.tombstones,
        nowMs: mergeNow,
      );
      mergedTombstones = state.tombstones;
      merged = {for (final n in state.notices) n.id: n};
    } else {
      merged = {for (final n in incomingNotices) n.id: n};
    }

    for (final item in local.where((i) => i.dirty && i.isLinked)) {
      final id = item.remoteId!;
      final base = merged[id] ?? QingsongNotice(id: id, title: item.title);
      merged[id] = base.copyWith(
        title: item.title,
        summary: item.note,
        category: item.category,
        deadline: item.deadline,
        status: item.isDone ? 'done' : 'todo',
        updatedAt: item.updatedAt,
      );
    }
    for (final edit in config.pendingNoticeEdits) {
      merged[edit.id] = edit;
    }
    final notices = merged.values.where((n) => !hidden.contains(n.id)).toList();
    final explicitDeletedIds = mergedTombstones == null
        ? const <String>{}
        : {for (final t in mergedTombstones) t.id, ...config.pendingDeleteIds};
    final plan = planRemoteMerge(
      local,
      notices,
      mergeMode: snapshot.isMergeMode,
      explicitDeletedIds: explicitDeletedIds,
    );
    await repository.applyMergePlan(plan);

    await noticeCacheStore?.save(notices);
    return SyncResult(
      fromOfflineMailbox: snapshot.fromOfflineMailbox,
      pushAlerts: snapshot.pushAlerts,
      lastEventId: snapshot.lastEventId,
      serverTime: snapshot.serverTime,
      uploaded: uploaded,
      statusPushed: pushed,
      inserted: plan.inserts.length,
      updated: plan.updates.length,
      removed: plan.deletes.length,
      warnings: warnings,
      fetchedNotices: notices,
      mergedTombstones: mergedTombstones,
      isMergeMode: snapshot.isMergeMode,
    );
  }
}
