/// 轻松日程双向同步：先推后拉（docs/QINGSONG_INTEGRATION.md §5）。不依赖 Flutter。
library;

import '../../data/repositories/repositories.dart';
import '../../domain/models/qingsong_notice.dart';
import '../../domain/services/agenda_sync_rules.dart';
import 'qingsong_client.dart';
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

  String get summary {
    final parts = <String>[
      if (uploaded > 0) '上传 $uploaded 条',
      if (statusPushed > 0) '同步状态 $statusPushed 条',
      if (inserted > 0) '新增 $inserted 条',
      if (updated > 0) '更新 $updated 条',
      if (removed > 0) '移除 $removed 条',
    ];
    return parts.isEmpty ? '已是最新' : parts.join('，');
  }
}

class QingsongSyncService {
  const QingsongSyncService({required this.api, required this.repository, this.noticeCacheStore});

  final QingsongApi api;
  final AgendaRepository repository;
  final QingsongNoticeCacheStore? noticeCacheStore;

  Future<SyncResult> sync({int lastSnapshotAt = 0}) async {
    final client = api;
    if (client is QingsongRelayExtensions) {
      final uploads = await repository.pendingUploads();
      final changes = await repository.pendingStatusChanges();
      final snapshot = await client.syncAll(
        createItems: uploads,
        statusChanges: [
          for (final item in changes) (id: item.remoteId!, status: item.isDone ? 'done' : 'todo'),
        ],
      );
      if (snapshot.fromOfflineMailbox && snapshot.serverTime < lastSnapshotAt) {
        throw const QingsongException('电脑离线，信箱快照早于本机日程，已保留本机数据');
      }
      final warnings = [...snapshot.warnings];
      var uploaded = 0;
      var pushed = 0;
      if (!snapshot.fromOfflineMailbox) {
        for (final item in uploads) {
          final id = snapshot.createdMap[item.clientId];
          if (id == null) {
            warnings.add('「${item.title}」没能同步到电脑');
            continue;
          }
          await repository.markUploaded(item.id, id);
          uploaded++;
          // A new item's remote id is only available after sync_response.
          if (item.isDone) {
            try {
              await client.setStatus(id, done: true);
              await repository.markStatusPushed(item.id, pushedDone: true);
            } on QingsongException {
              warnings.add('「${item.title}」完成状态待重试');
            }
          }
        }
        for (final item in changes) {
          if (snapshot.warnings.isNotEmpty &&
              !snapshot.notices.any((n) => n.id == item.remoteId && n.isDone == item.isDone)) {
            continue;
          }
          await repository.markStatusPushed(item.id, pushedDone: item.isDone);
          pushed++;
        }
      }
      final completed = {
        for (final item in uploads)
          if (item.isDone) snapshot.createdMap[item.clientId],
      };
      return merge(
        snapshot,
        uploaded: uploaded,
        pushed: pushed,
        warnings: warnings,
        completed: completed,
      );
    }

    final warnings = <String>[];

    // 1. 上行新建
    var uploaded = 0;
    final uploads = await repository.pendingUploads();
    if (uploads.isNotEmpty) {
      final ids = await api.createItems(uploads);
      for (final item in uploads) {
        final remoteId = ids[item.clientId];
        if (remoteId == null) {
          warnings.add('「${item.title}」没能同步到电脑');
          continue;
        }
        await repository.markUploaded(item.id, remoteId);
        uploaded++;
        // 上传前就勾了完成：远端新建的是待办，补推一次完成状态
        if (item.isDone) {
          try {
            await api.setStatus(remoteId, done: true);
            await repository.markStatusPushed(item.id, pushedDone: true);
          } on QingsongException catch (e) {
            warnings.add('「${item.title}」完成状态未同步：${e.message}');
            await repository.setDone(item.id, false);
            await repository.setDone(item.id, true); // 标记 dirty，下次重试
          }
        }
      }
    }

    // 2. 上行完成状态
    var statusPushed = 0;
    for (final item in await repository.pendingStatusChanges()) {
      try {
        await api.setStatus(item.remoteId!, done: item.isDone);
        await repository.markStatusPushed(item.id, pushedDone: item.isDone);
        statusPushed++;
      } on QingsongException catch (e) {
        if (e.isNotFound) {
          // 电脑上已删除：清掉 dirty，下行合并时会断开关联
          await repository.markStatusPushed(item.id, pushedDone: item.isDone);
        } else {
          rethrow;
        }
      }
    }

    // 3. 下行合并
    final notices = await api.fetchNotices();
    return merge(
      RelaySnapshot(notices: notices),
      uploaded: uploaded,
      pushed: statusPushed,
      warnings: warnings,
    );
  }

  Future<SyncResult> merge(
    RelaySnapshot snapshot, {
    int uploaded = 0,
    int pushed = 0,
    List<String> warnings = const [],
    Set<String?> completed = const {},
  }) async {
    final local = await repository.getAll();
    final dirty = {
      for (final item in local)
        if (item.dirty) item.remoteId: item.isDone,
    };
    final notices = [
      for (final n in snapshot.notices)
        if (dirty.containsKey(n.id))
          n.copyWith(status: dirty[n.id]! ? 'done' : 'todo')
        else if (completed.contains(n.id))
          n.copyWith(status: 'done')
        else
          n,
    ];
    final plan = planRemoteMerge(local, notices);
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
    );
  }
}
