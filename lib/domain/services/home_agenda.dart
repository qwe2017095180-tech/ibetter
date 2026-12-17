import '../date_key.dart' as dk;
import '../models/agenda_item.dart';
import 'qingsong_board_rules.dart';

class HomeAgenda {
  const HomeAgenda(this.items,this.total,this.allDone);
  final List<AgendaItem> items;
  final int total;
  final bool allDone;
  int get remaining=>total-items.length;
}

/// Ascending local timestamps naturally place overdue entries before future ones.
/// Legacy undated todos have a fallback creation date in Drift, never a real DDL.
HomeAgenda selectHomeAgenda(List<AgendaItem> visible,{Set<String> undated=const {}}){
 final pending=[
  for(final (index,item) in visible.indexed)
   if(!item.isDone)(item:item,index:index,
    due:undated.contains(item.remoteId)?null:parseNoticeDeadline(item.deadline)?.millisecondsSinceEpoch)
 ];
 pending.sort((a,b){
  final date=(a.due??9000000000000000).compareTo(b.due??9000000000000000);
  if(date!=0)return date;
  final created=a.item.createdAt.compareTo(b.item.createdAt);
  return created==0?a.index.compareTo(b.index):created;
 });
 return HomeAgenda([for(final row in pending.take(3))row.item],pending.length,
   visible.isNotEmpty && pending.isEmpty);
}

String homeDateLabel(AgendaItem item,DateTime now){
 final d=parseNoticeDeadline(item.deadline);
 if(d==null)return '无截止';
 final day=dk.isSameDay(d,now)?'今天':dk.isSameDay(d,dk.addDays(now,1))?'明天':
  formatNoticeDeadline(item.date,now);
 return '$day ${item.timeLabel??'全天'}';
}
