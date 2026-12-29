import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/domain/services/multi_device_merge.dart';

void main() {
  const dayMs = 86400 * 1000;
  const hourMs = 3600 * 1000;
  const baseNow = 1798000000000;

  group('QingsongNotice & SyncTombstone serialization', () {
    test('round-trips originDeviceId and remains compatible with legacy JSON', () {
      final legacy = QingsongNotice.tryParse({
        'id': 'n1',
        'title': '旧缓存通知',
        'status': 'todo',
        'deadline': '2026-12-20',
      });
      expect(legacy, isNotNull);
      expect(legacy!.originDeviceId, isNull);
      expect(legacy.toJson().containsKey('originDeviceId'), isFalse);

      final modern = legacy.copyWith(originDeviceId: 'pc-0123456789abcdef');
      expect(modern.originDeviceId, 'pc-0123456789abcdef');
      final reparsed = QingsongNotice.tryParse(modern.toJson());
      expect(reparsed, modern);
      expect(reparsed.hashCode, modern.hashCode);

      const tomb = SyncTombstone(id: 'n-del', deletedAt: baseNow);
      expect(SyncTombstone.tryParse(tomb.toJson()), tomb);
      expect(SyncTombstone.tryParse({'id': '', 'deletedAt': baseNow}), isNull);
      expect(SyncTombstone.tryParse({'id': 'x', 'deletedAt': -1}), isNull);
      expect(SyncTombstone.tryParse({'id': 'x', 'deletedAt': double.nan}), isNull);
    });
  });

  group('pruneTombstones & mergeTombstones', () {
    test('deduplicates by max deletedAt, evicts older than 30 days, and caps at 200', () {
      final merged = mergeTombstones(
        [
          const SyncTombstone(id: 'dup', deletedAt: baseNow - 5 * dayMs),
          const SyncTombstone(id: 'expired', deletedAt: baseNow - 30 * dayMs - 1),
          const SyncTombstone(id: 'boundary', deletedAt: baseNow - 30 * dayMs),
        ],
        [
          const SyncTombstone(id: 'dup', deletedAt: baseNow - 1 * dayMs),
          const SyncTombstone(id: 'fresh', deletedAt: baseNow),
        ],
        baseNow,
      );
      expect(merged.map((t) => t.id).toList(), ['fresh', 'dup', 'boundary']);
      expect(merged.singleWhere((t) => t.id == 'dup').deletedAt, baseNow - 1 * dayMs);

      final bulk = [
        for (var i = 0; i < 230; i++) SyncTombstone(id: 't-$i', deletedAt: baseNow - i * 1000),
      ];
      final pruned = pruneTombstones(bulk, baseNow);
      expect(pruned, hasLength(200));
      expect(pruned.first.id, 't-0');
      expect(pruned.last.id, 't-199');
    });
  });

  group('compactRelayNotices', () {
    test('keeps all active notices, caps archived to 20 most recent, and truncates archived detail', () {
      final longDetail = '甲' * 180;
      final input = <QingsongNotice>[
        QingsongNotice(id: 'active-1', title: '活跃通知', detail: longDetail, status: 'new'),
        QingsongNotice(id: 'active-2', title: '待办通知', detail: longDetail, status: 'todo'),
        const QingsongNotice(id: 'local:1', title: '仅本地', status: 'todo'),
        for (var i = 0; i < 25; i++)
          QingsongNotice(
            id: 'arch-$i',
            title: '归档 $i',
            detail: longDetail,
            status: i.isEven ? 'done' : 'skip',
            archivedAt: baseNow - i * 1000,
          ),
      ];

      final compacted = compactRelayNotices(input);
      expect(compacted.where((n) => n.isLocalOnly), isEmpty);
      expect(compacted.where((n) => !n.isArchived), hasLength(2));
      expect(compacted.firstWhere((n) => n.id == 'active-1').detail.length, 180);

      final archived = compacted.where((n) => n.isArchived).toList();
      expect(archived, hasLength(20));
      expect(archived.first.id, 'arch-0');
      expect(archived.last.id, 'arch-19');
      expect(archived.every((n) => n.detail.length == 120), isTrue);
    });
  });

  group('mergeMultiDeviceState', () {
    test('merges LWW by timestamp, status priority, detail length, and suppresses tombstones', () {
      const macOnly = QingsongNotice(
        id: 'mac-only',
        title: 'Mac 独占通知',
        deadline: '2026-12-28',
        status: 'todo',
        updatedAt: baseNow - 2000,
        originDeviceId: 'pc-mac',
      );
      const winOnly = QingsongNotice(
        id: 'win-only',
        title: 'Win 独占通知',
        deadline: '2026-12-29',
        status: 'new',
        updatedAt: baseNow - 1000,
        originDeviceId: 'pc-win',
      );
      const lwwOld = QingsongNotice(
        id: 'same-ts-diff',
        title: '旧版',
        status: 'new',
        updatedAt: baseNow - 5000,
      );
      const lwwNew = QingsongNotice(
        id: 'same-ts-diff',
        title: '新版',
        status: 'todo',
        updatedAt: baseNow - 1000,
      );
      const tieTodo = QingsongNotice(
        id: 'tie-status',
        title: '状态平局',
        status: 'todo',
        updatedAt: baseNow - 1000,
      );
      const tieDone = QingsongNotice(
        id: 'tie-status',
        title: '状态平局',
        status: 'done',
        updatedAt: baseNow - 1000,
      );
      const tieShort = QingsongNotice(
        id: 'tie-detail',
        title: '正文平局',
        detail: '短正文',
        status: 'todo',
        updatedAt: baseNow - 1000,
      );
      const tieLong = QingsongNotice(
        id: 'tie-detail',
        title: '正文平局',
        detail: '这是一段更完整的正文内容',
        status: 'todo',
        updatedAt: baseNow - 1000,
      );
      const deletedOld = QingsongNotice(
        id: 'tomb-kill',
        title: '会被墓碑压制',
        updatedAt: baseNow - 3000,
      );
      const resurrectedNew = QingsongNotice(
        id: 'tomb-survive',
        title: '墓碑后重新更新',
        updatedAt: baseNow - 500,
      );

      final forward = mergeMultiDeviceState(
        localNotices: const [macOnly, lwwOld, tieTodo, tieShort, deletedOld, resurrectedNew],
        remoteNotices: const [winOnly, lwwNew, tieDone, tieLong],
        localTombstones: const [SyncTombstone(id: 'tomb-survive', deletedAt: baseNow - 1000)],
        remoteTombstones: const [SyncTombstone(id: 'tomb-kill', deletedAt: baseNow - 2000)],
        nowMs: baseNow,
      );

      expect(forward.changed, isTrue);
      final byId = {for (final n in forward.notices) n.id: n};
      expect(byId.keys, containsAll(['mac-only', 'win-only', 'same-ts-diff', 'tie-status', 'tie-detail', 'tomb-survive']));
      expect(byId.containsKey('tomb-kill'), isFalse);
      expect(byId['same-ts-diff']!.title, '新版');
      expect(byId['tie-status']!.status, 'done');
      expect(byId['tie-detail']!.detail, '这是一段更完整的正文内容');

      // Commutativity: swapping local and remote converges to identical notices & tombstones.
      final reverse = mergeMultiDeviceState(
        localNotices: const [winOnly, lwwNew, tieDone, tieLong],
        remoteNotices: const [macOnly, lwwOld, tieTodo, tieShort, deletedOld, resurrectedNew],
        localTombstones: const [SyncTombstone(id: 'tomb-kill', deletedAt: baseNow - 2000)],
        remoteTombstones: const [SyncTombstone(id: 'tomb-survive', deletedAt: baseNow - 1000)],
        nowMs: baseNow,
      );
      expect(reverse.notices.toSet(), forward.notices.toSet());
      expect(reverse.tombstones, forward.tombstones);

      // Idempotency: re-merging the same remote state reports changed == false.
      final repeat = mergeMultiDeviceState(
        localNotices: forward.notices,
        remoteNotices: const [winOnly, lwwNew, tieDone, tieLong],
        localTombstones: forward.tombstones,
        remoteTombstones: const [SyncTombstone(id: 'tomb-kill', deletedAt: baseNow - 2000)],
        nowMs: baseNow,
      );
      expect(repeat.changed, isFalse);
    });

    test('deduplicates cross-device notices with same deadline date and records loser tombstone', () {
      const macCard = QingsongNotice(
        id: 'mac-002',
        title: '提交计算机组成原理课程实验报告！',
        detail: '完整说明：请把 PDF 上传到超星学习通课程平台并附上源码压缩包。',
        category: '作业',
        deadline: '2026-12-30 22:00',
        status: 'todo',
        group: '计组课程群',
        createdAt: baseNow - 5000,
        updatedAt: baseNow - 4000,
        originDeviceId: 'pc-mac',
      );
      const winCard = QingsongNotice(
        id: 'win-001',
        title: '提交计算机组成原理课程实验报告',
        detail: '简短版',
        category: '作业',
        deadline: '2026-12-30',
        status: 'done',
        group: '计组课程群',
        externalId: 'ib-ext-1',
        createdAt: baseNow - 3000,
        updatedAt: baseNow - 1000,
        originDeviceId: 'pc-win',
      );

      final result = mergeMultiDeviceState(
        localNotices: const [macCard],
        remoteNotices: const [winCard],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );

      expect(result.notices, hasLength(1));
      final kept = result.notices.single;
      // externalId wins primary ID selection even though createdAt is later.
      expect(kept.id, 'win-001');
      expect(kept.externalId, 'ib-ext-1');
      // Newer updatedAt wins status ('done'), while preserving richer deadline and fuller detail.
      expect(kept.status, 'done');
      expect(kept.deadline, '2026-12-30 22:00');
      expect(kept.detail, macCard.detail);
      // Loser ID enters tombstones.
      expect(result.tombstones, contains(const SyncTombstone(id: 'mac-002', deletedAt: baseNow)));
    });

    test('deduplicates fuzzy title >= 0.88 but blocks contradictory numbers or stage words', () {
      // Fuzzy title with Jaccard >= 0.88 and same deadline -> should merge.
      const fuzzyA = QingsongNotice(
        id: 'a1',
        title: '提交计算机组成原理课程实验报告',
        deadline: '2026-12-30',
        createdAt: baseNow - 2000,
      );
      const fuzzyB = QingsongNotice(
        id: 'b1',
        title: '交计算机组成原理课程实验报告',
        deadline: '2026-12-30',
        createdAt: baseNow - 1000,
      );
      final fuzzyMerged = mergeMultiDeviceState(
        localNotices: const [fuzzyA],
        remoteNotices: const [fuzzyB],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );
      expect(fuzzyMerged.notices.map((n) => n.id), ['a1']);
      expect(fuzzyMerged.tombstones.map((t) => t.id), ['b1']);

      // Contradictory numbers ("第3次" vs "第4次") with raw bigram Jaccard >= 0.88 -> must NOT merge.
      const hw3 = QingsongNotice(
        id: 'hw3',
        title: '关于2026年秋季学期面向对象程序设计课程第3次实验报告提交的通知',
        deadline: '2026-12-30',
        createdAt: baseNow - 2000,
      );
      const hw4 = QingsongNotice(
        id: 'hw4',
        title: '关于2026年秋季学期面向对象程序设计课程第4次实验报告提交的通知',
        deadline: '2026-12-30',
        createdAt: baseNow - 1000,
      );
      final hwResult = mergeMultiDeviceState(
        localNotices: const [hw3],
        remoteNotices: const [hw4],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );
      expect(hwResult.notices, hasLength(2));
      expect(hwResult.tombstones, isEmpty);

      // Contradictory stage words ("初选" vs "补选") with raw bigram Jaccard >= 0.88 -> must NOT merge.
      const stageA = QingsongNotice(
        id: 'st-a',
        title: '关于2026年秋季学期全校本科生公共必修课程选课系统开放安排通知初选',
        deadline: '2026-12-30',
        createdAt: baseNow - 2000,
      );
      const stageB = QingsongNotice(
        id: 'st-b',
        title: '关于2026年秋季学期全校本科生公共必修课程选课系统开放安排通知补选',
        deadline: '2026-12-30',
        createdAt: baseNow - 1000,
      );
      final stageResult = mergeMultiDeviceState(
        localNotices: const [stageA],
        remoteNotices: const [stageB],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );
      expect(stageResult.notices, hasLength(2));
    });

    test('deduplicates undated same-group within 48h and one-sided deadline within 24h', () {
      // Condition (b): both undated, same group, within 48h -> merge.
      const u1 = QingsongNotice(
        id: 'u-mac',
        title: '宿舍区消杀通知',
        group: '宿舍群',
        createdAt: baseNow - 30 * hourMs,
      );
      const u2 = QingsongNotice(
        id: 'u-win',
        title: '宿舍区消杀通知！',
        group: '宿舍群',
        createdAt: baseNow - 10 * hourMs,
      );
      const uFar = QingsongNotice(
        id: 'u-old',
        title: '宿舍区消杀通知',
        group: '宿舍群',
        createdAt: baseNow - 90 * hourMs,
      );
      final undatedRes = mergeMultiDeviceState(
        localNotices: const [u1, uFar],
        remoteNotices: const [u2],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );
      expect(undatedRes.notices.map((n) => n.id).toSet(), {'u-old', 'u-mac'});
      expect(undatedRes.tombstones.map((t) => t.id), ['u-win']);

      // Condition (c): one-sided deadline, exact normalized title, same group, within 24h -> merge & keep deadline.
      const cNoDate = QingsongNotice(
        id: 'c-1',
        title: '英语四级报名提醒',
        group: '年级群',
        createdAt: baseNow - 10 * hourMs,
        updatedAt: baseNow - 1 * hourMs,
      );
      const cWithDate = QingsongNotice(
        id: 'c-2',
        title: '英语四级报名提醒。',
        deadline: '2026-12-31 17:00',
        group: '年级群',
        createdAt: baseNow - 5 * hourMs,
        updatedAt: baseNow - 5 * hourMs,
      );
      final oneSided = mergeMultiDeviceState(
        localNotices: const [cNoDate],
        remoteNotices: const [cWithDate],
        localTombstones: const [],
        remoteTombstones: const [],
        nowMs: baseNow,
      );
      expect(oneSided.notices, hasLength(1));
      expect(oneSided.notices.single.id, 'c-1');
      expect(oneSided.notices.single.deadline, '2026-12-31 17:00');
      expect(oneSided.tombstones.map((t) => t.id), ['c-2']);
    });
  });
}
