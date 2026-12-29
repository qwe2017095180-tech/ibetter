import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/domain/models/agenda_item.dart';
import 'package:ibetter/domain/models/qingsong_notice.dart';
import 'package:ibetter/domain/services/agenda_sync_rules.dart';
import 'package:ibetter/domain/services/home_agenda.dart';

void main() {
  group('parseDeadline', () {
    test('parses date + HH:mm and date-only', () {
      expect(parseDeadline('2026-11-25 16:30'), (date: '2026-11-25', minutes: 16 * 60 + 30));
      expect(parseDeadline('2026-11-25'), (date: '2026-11-25', minutes: null));
      expect(parseDeadline('2026-11-25T08:05'), (date: '2026-11-25', minutes: 8 * 60 + 5));
      expect(parseDeadline('invalid'), isNull);
      expect(parseDeadline(null), isNull);
    });
  });

  group('mapNoticeToAgenda', () {
    test('maps deadline notice regardless of new/todo status', () {
      const n = QingsongNotice(
        id: 'n1',
        title: '交设计表达作业',
        summary: 'A3 纸 5 视图',
        category: '作业',
        deadline: '2026-11-25 16:00',
        status: 'new',
        group: '设计班群',
      );
      final e = mapNoticeToAgenda(n);
      expect(e, isNotNull);
      expect(e!.date, '2026-11-25');
      expect(e.minutesOfDay, 960);
      expect(e.title, '交设计表达作业');
      expect(e.note, 'A3 纸 5 视图');
      expect(e.origin, '设计班群');
      expect(e.isDone, isFalse);
    });

    test('skips skip-status and new-status without deadline', () {
      expect(
        mapNoticeToAgenda(const QingsongNotice(
          id: 'n2',
          title: '忽略通知',
          deadline: '2026-11-25',
          status: 'skip',
        )),
        isNull,
      );
      expect(
        mapNoticeToAgenda(QingsongNotice(
          id: 'n3',
          title: '普通新通知',
          status: 'new',
          createdAt: DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch,
        )),
        isNull,
      );
    });

    test('places todo notice without deadline on its createdAt date', () {
      final created = DateTime(2026, 11, 25, 9, 30).millisecondsSinceEpoch;
      final e = mapNoticeToAgenda(QingsongNotice(
        id: 'n4',
        title: '社团会议',
        status: 'todo',
        category: '活动',
        createdAt: created,
      ));
      expect(e, isNotNull);
      expect(e!.date, '2026-11-25');
      expect(e.minutesOfDay, isNull);
    });
  });

  group('planRemoteMerge', () {
    test('inserts new remote, links externalId without duplicate, preserves dirty local', () {
      final local = [
        const AgendaItem(
          id: 1,
          date: '2026-11-25',
          title: '去图书馆还书',
          clientId: 'ib-local-1',
          source: AgendaSource.local,
          syncToRemote: true,
        ),
        const AgendaItem(
          id: 2,
          date: '2026-11-25',
          title: '已有远端项',
          clientId: 'qs-n2',
          remoteId: 'n2',
          source: AgendaSource.qingsong,
          isDone: true,
          dirty: true, // local change not yet pushed
        ),
        const AgendaItem(
          id: 3,
          date: '2026-11-25',
          title: '电脑已删未完成',
          clientId: 'qs-gone',
          remoteId: 'gone',
          source: AgendaSource.qingsong,
          isDone: false,
        ),
        const AgendaItem(
          id: 4,
          date: '2026-11-25',
          title: '本地创建但电脑已删',
          clientId: 'ib-gone',
          remoteId: 'gone-local',
          source: AgendaSource.local,
        ),
      ];

      final notices = [
        const QingsongNotice(
          id: 'r-from-local',
          title: '去图书馆还书',
          deadline: '2026-11-25',
          status: 'done',
          externalId: 'ib-local-1',
        ),
        const QingsongNotice(
          id: 'n2',
          title: '已有远端项（改名）',
          deadline: '2026-11-25 18:00',
          status: 'todo',
          category: '作业',
        ),
        const QingsongNotice(
          id: 'n-brand-new',
          title: '新作业通知',
          deadline: '2026-11-26 20:00',
          status: 'new',
          category: '作业',
        ),
      ];

      final plan = planRemoteMerge(local, notices);

      expect(plan.inserts.map((e) => e.remoteId), ['n-brand-new']);
      expect(plan.deletes, [3]);
      expect(plan.detaches, [4]);

      final u1 = plan.updates.singleWhere((u) => u.id == 1);
      expect(u1.remoteId, 'r-from-local');
      expect(u1.isDone, isTrue);
      expect(u1.content, isNull); // local content untouched

      // Dirty item protects both local content and local done status until pushed.
      expect(plan.updates.where((u) => u.id == 2), isEmpty);
    });

    test('pulls PC edits for clean linked local items and normalizes legacy 日程 category', () {
      const local = [
        AgendaItem(
          id: 10,
          date: '2026-11-25',
          title: '旧标题',
          category: '日程',
          clientId: 'ib-10',
          remoteId: 'n10',
          source: AgendaSource.local,
          dirty: false,
          updatedAt: 1000,
        ),
      ];
      const notices = [
        QingsongNotice(
          id: 'n10',
          title: '电脑改后的标题',
          deadline: '2026-11-26 14:30',
          category: '作业',
          summary: '补充说明',
          status: 'todo',
          externalId: 'ib-10',
          updatedAt: 2000,
        ),
      ];
      final plan = planRemoteMerge(local, notices);
      final u = plan.updates.single;
      expect(u.id, 10);
      expect(u.content?.title, '电脑改后的标题');
      expect(u.content?.date, '2026-11-26');
      expect(u.content?.minutesOfDay, 14 * 60 + 30);
      expect(u.content?.category, '作业');
      expect(normalizeNoticeCategory('日程'), '其他');
      expect(normalizeNoticeCategory('通知'), '通知');
    });

    test('selectHomeAgenda prioritizes shortest DDL (overdue first), caps at 3, tracks remaining', () {
      const items = [
        AgendaItem(id: 1, date: '2026-11-28', minutesOfDay: 600, title: '最远', clientId: 'a'),
        AgendaItem(id: 2, date: '2026-11-24', minutesOfDay: 1200, title: '已逾期', clientId: 'b'),
        AgendaItem(id: 3, date: '2026-11-25', minutesOfDay: 1080, title: '今晚DDL', clientId: 'c'),
        AgendaItem(id: 4, date: '2026-11-26', title: '明天全天', clientId: 'd'),
        AgendaItem(id: 5, date: '2026-11-23', title: '已完成不占名额', clientId: 'e', isDone: true),
      ];
      final picked = selectHomeAgenda(items);
      expect(picked.total, 4);
      expect(picked.remaining, 1);
      expect(picked.allDone, isFalse);
      expect(picked.items.map((e) => e.id), [2, 3, 4]);

      final allDone = selectHomeAgenda([items.last]);
      expect(allDone.items, isEmpty);
      expect(allDone.allDone, isTrue);
    });

    test('mergeMode keeps missing qingsong items unless explicitly tombstoned', () {
      const local = [
        AgendaItem(
          id: 1,
          date: '2026-12-28',
          title: 'Mac 条目（不在 Win 快照中）',
          clientId: 'qs-mac-1',
          remoteId: 'mac-1',
          source: AgendaSource.qingsong,
        ),
        AgendaItem(
          id: 2,
          date: '2026-12-28',
          title: '明确被墓碑删除的条目',
          clientId: 'qs-del-1',
          remoteId: 'del-1',
          source: AgendaSource.qingsong,
        ),
        AgendaItem(
          id: 3,
          date: '2026-12-28',
          title: '本地新建且不在快照中',
          clientId: 'ib-local-keep',
          remoteId: 'local-keep',
          source: AgendaSource.local,
        ),
        AgendaItem(
          id: 4,
          date: '2026-12-28',
          title: '本地新建但被明确墓碑删除',
          clientId: 'ib-local-del',
          remoteId: 'local-del',
          source: AgendaSource.local,
        ),
      ];

      final plan = planRemoteMerge(
        local,
        const [],
        mergeMode: true,
        explicitDeletedIds: const {'del-1', 'local-del'},
      );
      expect(plan.deletes, [2]);
      expect(plan.detaches, [4]);
    });
  });
}
