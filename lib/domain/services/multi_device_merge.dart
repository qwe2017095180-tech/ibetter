/// 多设备确定性合并与跨设备重复通知去重（协议 v2.2）。
/// 纯 Dart，不依赖 Flutter，便于单测并与 PC 端严格对齐。
library;

import '../models/qingsong_notice.dart';

const int defaultTombstoneMaxAgeMs = 30 * 86400 * 1000;
const int defaultTombstoneMaxCount = 200;
const int _ms24Hours = 24 * 60 * 60 * 1000;
const int _ms48Hours = 48 * 60 * 60 * 1000;

class MultiDeviceMergeResult {
  const MultiDeviceMergeResult({
    required this.notices,
    required this.tombstones,
    required this.changed,
  });

  final List<QingsongNotice> notices;
  final List<SyncTombstone> tombstones;
  final bool changed;
}

/// 按过期时间（默认 30 天）与数量上限（默认 200 条，按 deletedAt 降序）裁剪墓碑，
/// 同时对同 ID 取最大 deletedAt。
List<SyncTombstone> pruneTombstones(
  List<SyncTombstone> items,
  int nowMs, {
  int maxAgeMs = defaultTombstoneMaxAgeMs,
  int maxCount = defaultTombstoneMaxCount,
}) {
  if (items.isEmpty || maxCount <= 0) return const [];
  final cutoff = nowMs - maxAgeMs;
  final byId = <String, SyncTombstone>{};
  for (final item in items) {
    if (item.id.isEmpty || item.deletedAt < cutoff) continue;
    final prev = byId[item.id];
    if (prev == null || item.deletedAt > prev.deletedAt) {
      byId[item.id] = item;
    }
  }
  final sorted = byId.values.toList()
    ..sort((a, b) {
      final cmp = b.deletedAt.compareTo(a.deletedAt);
      return cmp != 0 ? cmp : a.id.compareTo(b.id);
    });
  return sorted.length <= maxCount ? sorted : sorted.sublist(0, maxCount);
}

/// 合并两份墓碑列表：同 ID 取 max(deletedAt)，并按 30 天与 200 条上限裁剪。
List<SyncTombstone> mergeTombstones(
  List<SyncTombstone> a,
  List<SyncTombstone> b,
  int nowMs, {
  int maxAgeMs = defaultTombstoneMaxAgeMs,
  int maxCount = defaultTombstoneMaxCount,
}) =>
    pruneTombstones([...a, ...b], nowMs, maxAgeMs: maxAgeMs, maxCount: maxCount);

/// 生成上行离线接力快照：保留全部活跃通知（new/todo）+ 最近 [maxArchived] 条归档，
/// 归档条目的 detail 截断至 120 字以防中继分片超限。
List<QingsongNotice> compactRelayNotices(
  List<QingsongNotice> notices, {
  int maxArchived = 20,
}) {
  final active = <QingsongNotice>[];
  final archived = <QingsongNotice>[];
  for (final n in notices) {
    if (n.isLocalOnly) continue;
    if (n.isArchived) {
      archived.add(n);
    } else {
      active.add(n);
    }
  }
  archived.sort((a, b) {
    final tsA = a.archivedAt ?? _effectiveTimestamp(a);
    final tsB = b.archivedAt ?? _effectiveTimestamp(b);
    final cmp = tsB.compareTo(tsA);
    return cmp != 0 ? cmp : a.id.compareTo(b.id);
  });
  final limit = maxArchived < 0 ? 0 : maxArchived;
  final keptArchived = <QingsongNotice>[
    for (final n in archived.take(limit))
      n.detail.length > 120 ? n.copyWith(detail: n.detail.substring(0, 120)) : n,
  ];
  return [...active, ...keptArchived];
}

/// 按协议 v2.2 执行多设备确定性合并：
/// 1. 合并并裁剪墓碑；
/// 2. 墓碑裁决（deletedAt >= effectiveTimestamp 过滤）；
/// 3. 同 ID LWW 合并；
/// 4. 跨设备重复通知语义去重（选主 ID、副 ID 入墓碑、保留较完整字段）。
MultiDeviceMergeResult mergeMultiDeviceState({
  required List<QingsongNotice> localNotices,
  required List<QingsongNotice> remoteNotices,
  required List<SyncTombstone> localTombstones,
  required List<SyncTombstone> remoteTombstones,
  required int nowMs,
}) {
  final initialTombstones = mergeTombstones(localTombstones, remoteTombstones, nowMs);
  final tombstoneMap = <String, int>{for (final t in initialTombstones) t.id: t.deletedAt};

  final byId = <String, QingsongNotice>{};
  void absorb(List<QingsongNotice> source) {
    for (final n in source) {
      final deletedAt = tombstoneMap[n.id];
      if (deletedAt != null && deletedAt >= _effectiveTimestamp(n)) continue;
      final existing = byId[n.id];
      byId[n.id] = existing == null ? n : _mergeSameId(existing, n);
    }
  }

  absorb(localNotices);
  absorb(remoteNotices);

  // 按主 ID 偏好顺序稳定排序，保证不同端以任意顺序合并都能收敛到完全一致的主 ID。
  final candidates = byId.values.toList()..sort(_comparePrimaryIdPreference);
  final deduped = <QingsongNotice>[];

  for (final candidate in candidates) {
    var matchedIndex = -1;
    for (var i = 0; i < deduped.length; i++) {
      if (_isCrossDeviceDuplicate(deduped[i], candidate)) {
        matchedIndex = i;
        break;
      }
    }
    if (matchedIndex < 0) {
      deduped.add(candidate);
      continue;
    }
    final existing = deduped[matchedIndex];
    final primaryIsExisting = _comparePrimaryIdPreference(existing, candidate) <= 0;
    final primary = primaryIsExisting ? existing : candidate;
    final secondary = primaryIsExisting ? candidate : existing;
    deduped[matchedIndex] = _mergeCrossDevicePair(primary, secondary);
    final prevDeletedAt = tombstoneMap[secondary.id];
    if (prevDeletedAt == null || nowMs > prevDeletedAt) {
      tombstoneMap[secondary.id] = nowMs;
    }
  }

  final finalTombstones = pruneTombstones(
    [for (final e in tombstoneMap.entries) SyncTombstone(id: e.key, deletedAt: e.value)],
    nowMs,
  );
  final finalTombstoneMap = {for (final t in finalTombstones) t.id: t.deletedAt};
  final finalNotices = [
    for (final n in deduped)
      if (finalTombstoneMap[n.id] == null ||
          finalTombstoneMap[n.id]! < _effectiveTimestamp(n))
        n,
  ];

  final changed =
      !_sameNoticeSet(localNotices, finalNotices) ||
      !_sameTombstoneSet(localTombstones, finalTombstones);

  return MultiDeviceMergeResult(
    notices: finalNotices,
    tombstones: finalTombstones,
    changed: changed,
  );
}

int _effectiveTimestamp(QingsongNotice n) {
  final u = n.updatedAt;
  if (u != null && u > 0) return u;
  final c = n.createdAt;
  if (c != null && c > 0) return c;
  return 0;
}

int _statusPriority(String status) => switch (status) {
      'done' => 4,
      'skip' => 3,
      'todo' => 2,
      'new' => 1,
      _ => 0,
    };

/// 返回正数表示 [a] 胜出，负数表示 [b] 胜出，0 表示完全平局。
int _compareNoticePriority(QingsongNotice a, QingsongNotice b) {
  final tsCmp = _effectiveTimestamp(a).compareTo(_effectiveTimestamp(b));
  if (tsCmp != 0) return tsCmp;
  final statusCmp = _statusPriority(a.status).compareTo(_statusPriority(b.status));
  if (statusCmp != 0) return statusCmp;
  final detailCmp = a.detail.length.compareTo(b.detail.length);
  if (detailCmp != 0) return detailCmp;
  final titleCmp = a.title.compareTo(b.title);
  if (titleCmp != 0) return titleCmp;
  final summaryCmp = a.summary.length.compareTo(b.summary.length);
  if (summaryCmp != 0) return summaryCmp;
  final deadlineCmp = (a.deadline ?? '').compareTo(b.deadline ?? '');
  if (deadlineCmp != 0) return deadlineCmp;
  return a.id.compareTo(b.id);
}

QingsongNotice _mergeSameId(QingsongNotice a, QingsongNotice b) {
  final aWins = _compareNoticePriority(a, b) >= 0;
  final winner = aWins ? a : b;
  final loser = aWins ? b : a;
  return QingsongNotice(
    id: winner.id,
    title: winner.title.isNotEmpty ? winner.title : loser.title,
    summary: winner.summary,
    detail: winner.detail,
    category: winner.category,
    deadline: winner.deadline,
    status: winner.status,
    group: winner.group.isNotEmpty ? winner.group : loser.group,
    externalId: winner.externalId ?? loser.externalId,
    createdAt: _earliestPositive(winner.createdAt, loser.createdAt),
    updatedAt: winner.updatedAt ?? loser.updatedAt,
    archivedAt: winner.isArchived ? (winner.archivedAt ?? loser.archivedAt) : null,
    originDeviceId: winner.originDeviceId ?? loser.originDeviceId,
  );
}

/// 主 ID 选择优先级（返回值小于 0 表示 [a] 更适合当主 ID）：
/// 1. 有 externalId 优先；
/// 2. createdAt 更早者优先；
/// 3. id 字典序更小者优先。
int _comparePrimaryIdPreference(QingsongNotice a, QingsongNotice b) {
  final aExt = a.externalId != null && a.externalId!.isNotEmpty;
  final bExt = b.externalId != null && b.externalId!.isNotEmpty;
  if (aExt != bExt) return aExt ? -1 : 1;

  final aCreated = (a.createdAt != null && a.createdAt! > 0) ? a.createdAt : null;
  final bCreated = (b.createdAt != null && b.createdAt! > 0) ? b.createdAt : null;
  if (aCreated != null && bCreated != null && aCreated != bCreated) {
    return aCreated.compareTo(bCreated);
  }
  if (aCreated != null && bCreated == null) return -1;
  if (aCreated == null && bCreated != null) return 1;

  return a.id.compareTo(b.id);
}

QingsongNotice _mergeCrossDevicePair(QingsongNotice primary, QingsongNotice secondary) {
  final primaryWinsContent = _compareNoticePriority(primary, secondary) >= 0;
  final winner = primaryWinsContent ? primary : secondary;
  final loser = primaryWinsContent ? secondary : primary;

  final mergedDeadline = _pickRicherDeadline(winner.deadline, loser.deadline);
  final mergedDetail = _pickRicherDetail(winner.detail, loser.detail);
  final mergedSummary = winner.summary.isNotEmpty ? winner.summary : loser.summary;
  final mergedCategory = winner.category != '其他' ? winner.category : loser.category;
  final mergedGroup = winner.group.isNotEmpty ? winner.group : loser.group;

  return QingsongNotice(
    id: primary.id,
    title: winner.title.isNotEmpty ? winner.title : loser.title,
    summary: mergedSummary,
    detail: mergedDetail,
    category: mergedCategory,
    deadline: mergedDeadline,
    status: winner.status,
    group: mergedGroup,
    externalId: primary.externalId ?? secondary.externalId,
    createdAt: _earliestPositive(primary.createdAt, secondary.createdAt),
    updatedAt: _latestNullable(winner.updatedAt, loser.updatedAt),
    archivedAt: winner.isArchived ? (winner.archivedAt ?? loser.archivedAt) : null,
    originDeviceId: primary.originDeviceId ?? secondary.originDeviceId,
  );
}

String? _pickRicherDeadline(String? preferred, String? fallback) {
  final a = preferred?.trim();
  final b = fallback?.trim();
  if (a == null || a.isEmpty) return (b == null || b.isEmpty) ? null : b;
  if (b == null || b.isEmpty) return a;
  final dateA = _deadlineDatePart(a);
  final dateB = _deadlineDatePart(b);
  if (dateA != null && dateA == dateB && b.length > a.length) return b;
  return a;
}

String _pickRicherDetail(String preferred, String fallback) {
  if (preferred.isEmpty) return fallback;
  if (fallback.length > preferred.length &&
      (fallback.length - preferred.length >= 20 ||
          fallback.length >= (preferred.length * 1.3).round())) {
    return fallback;
  }
  return preferred;
}

int? _earliestPositive(int? a, int? b) {
  final validA = a != null && a > 0;
  final validB = b != null && b > 0;
  if (validA && validB) return a < b ? a : b;
  if (validA) return a;
  if (validB) return b;
  return a ?? b;
}

int? _latestNullable(int? a, int? b) {
  if (a != null && b != null) return a >= b ? a : b;
  return a ?? b;
}

final _punctAndSpaceRe = RegExp(
  r'[\s\u3000，。、；：！？“”‘’（）【】《》〈〉「」『』〔〕—…·～,.;:!?"'
  r"'()\[\]{}<>/\\|\-_+=~`@#$%^&*]+",
);
final _deadlineDateRe = RegExp(r'^(\d{4}-\d{2}-\d{2})');
final _ordinalRe = RegExp(r'第([零〇一二两三四五六七八九十百\d]+)');
final _cnStageNumRe = RegExp(
  r'([零〇一二两三四五六七八九十百]+)(?=[周次轮批期讲章课节届组场天月年面选])',
);
final _arabicNumRe = RegExp(r'\d+');
final _weekdayRe = RegExp(r'(?:星期|周|礼拜)([一二三四五六日天末])');
final _stageWordRe = RegExp(
  r'(退补选|预选|初选|正选|补选|退选|改选|重选|抢选|'
  r'总决赛|半决赛|海选|预赛|初赛|复赛|决赛|'
  r'初审|复审|终审|会审|'
  r'终面|初试|复试|笔试|面试|'
  r'期中|期末|补考|缓考|重修|免修|'
  r'开题|立项|中期|结题|答辩|'
  r'上半场|下半场|上学期|下学期|早场|晚场|上午|下午|晚上|春季|秋季|'
  r'[a-d][卷组班])',
);

String _toHalfWidthLower(String raw) {
  final buf = StringBuffer();
  for (final code in raw.codeUnits) {
    if (code >= 0xFF01 && code <= 0xFF5E) {
      buf.writeCharCode(code - 0xFEE0);
    } else {
      buf.writeCharCode(code);
    }
  }
  return buf.toString().toLowerCase();
}

String _normalizeTitle(String raw) =>
    _toHalfWidthLower(raw).trim().replaceAll(_punctAndSpaceRe, '');

String? _deadlineDatePart(String? deadline) {
  if (deadline == null) return null;
  final m = _deadlineDateRe.firstMatch(deadline.trim());
  return m?.group(1);
}

int? _createdTimestamp(QingsongNotice n) {
  if (n.createdAt != null && n.createdAt! > 0) return n.createdAt;
  if (n.updatedAt != null && n.updatedAt! > 0) return n.updatedAt;
  return null;
}

String? _parseChineseOrArabicInt(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final direct = int.tryParse(trimmed);
  if (direct != null) return direct.toString();
  const digits = {
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  const units = {'十': 10, '百': 100};
  var total = 0;
  var current = 0;
  var sawToken = false;
  for (final rune in trimmed.runes) {
    final ch = String.fromCharCode(rune);
    final d = digits[ch];
    if (d != null) {
      current = d;
      sawToken = true;
      continue;
    }
    final u = units[ch];
    if (u != null) {
      total += (current == 0 ? 1 : current) * u;
      current = 0;
      sawToken = true;
      continue;
    }
    return null;
  }
  if (!sawToken) return null;
  return (total + current).toString();
}

({Set<String> numbers, Set<String> stages}) _extractDiscriminators(String raw) {
  final text = _toHalfWidthLower(raw);
  final numbers = <String>{};
  for (final m in _ordinalRe.allMatches(text)) {
    final parsed = _parseChineseOrArabicInt(m.group(1)!);
    if (parsed != null) numbers.add(parsed);
  }
  for (final m in _cnStageNumRe.allMatches(text)) {
    final parsed = _parseChineseOrArabicInt(m.group(1)!);
    if (parsed != null) numbers.add(parsed);
  }
  for (final m in _arabicNumRe.allMatches(text)) {
    final parsed = _parseChineseOrArabicInt(m.group(0)!);
    if (parsed != null) numbers.add(parsed);
  }
  final stages = <String>{
    for (final m in _stageWordRe.allMatches(text)) m.group(0)!,
    for (final m in _weekdayRe.allMatches(text))
      'wk:${m.group(1) == '天' ? '日' : m.group(1)}',
  };
  return (numbers: numbers, stages: stages);
}

bool _setEquals(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);

bool _hasContradictoryTokens(String titleA, String titleB) {
  final a = _extractDiscriminators(titleA);
  final b = _extractDiscriminators(titleB);
  if ((a.numbers.isNotEmpty || b.numbers.isNotEmpty) && !_setEquals(a.numbers, b.numbers)) {
    return true;
  }
  if ((a.stages.isNotEmpty || b.stages.isNotEmpty) && !_setEquals(a.stages, b.stages)) {
    return true;
  }
  return false;
}

double _bigramJaccard(String normA, String normB) {
  final runesA = normA.runes.toList(growable: false);
  final runesB = normB.runes.toList(growable: false);
  if (runesA.length < 2 || runesB.length < 2) return 0.0;
  final setA = <String>{
    for (var i = 0; i < runesA.length - 1; i++) '${runesA[i]}:${runesA[i + 1]}',
  };
  final setB = <String>{
    for (var i = 0; i < runesB.length - 1; i++) '${runesB[i]}:${runesB[i + 1]}',
  };
  final intersection = setA.intersection(setB).length;
  final union = setA.length + setB.length - intersection;
  return union == 0 ? 0.0 : intersection / union;
}

bool _isCrossDeviceDuplicate(QingsongNotice a, QingsongNotice b) {
  if (a.id == b.id) return false;
  if (a.externalId != null && a.externalId!.isNotEmpty && a.externalId == b.externalId) {
    return true;
  }
  final normA = _normalizeTitle(a.title);
  final normB = _normalizeTitle(b.title);
  if (normA.isEmpty || normB.isEmpty) return false;

  final exactTitle = normA == normB;
  final similarTitle =
      exactTitle ||
      (!_hasContradictoryTokens(a.title, b.title) && _bigramJaccard(normA, normB) >= 0.88);
  if (!similarTitle) return false;

  final dateA = _deadlineDatePart(a.deadline);
  final dateB = _deadlineDatePart(b.deadline);

  // (a) 两者 deadline 均非空且日期部分 YYYY-MM-DD 相同
  if (dateA != null && dateB != null) {
    return dateA == dateB;
  }

  final groupA = a.group.trim();
  final groupB = b.group.trim();
  final tsA = _createdTimestamp(a);
  final tsB = _createdTimestamp(b);

  // (b) 两者 deadline 均为空、group 均非空且相同、且 |createdAt_a - createdAt_b| <= 48h
  if (dateA == null && dateB == null) {
    return groupA.isNotEmpty &&
        groupA == groupB &&
        tsA != null &&
        tsB != null &&
        (tsA - tsB).abs() <= _ms48Hours;
  }

  // (c) 仅一方 deadline 非空、标题规范化完全一致、group 相同且 |createdAt_a - createdAt_b| <= 24h
  return exactTitle &&
      groupA.isNotEmpty &&
      groupA == groupB &&
      tsA != null &&
      tsB != null &&
      (tsA - tsB).abs() <= _ms24Hours;
}

bool _sameNoticeSet(List<QingsongNotice> a, List<QingsongNotice> b) {
  if (a.length != b.length) return false;
  final mapA = <String, QingsongNotice>{};
  for (final n in a) {
    if (mapA.containsKey(n.id)) return false;
    mapA[n.id] = n;
  }
  for (final n in b) {
    if (mapA[n.id] != n) return false;
  }
  return true;
}

bool _sameTombstoneSet(List<SyncTombstone> a, List<SyncTombstone> b) {
  if (a.length != b.length) return false;
  final mapA = <String, SyncTombstone>{};
  for (final t in a) {
    if (mapA.containsKey(t.id)) return false;
    mapA[t.id] = t;
  }
  for (final t in b) {
    if (mapA[t.id] != t) return false;
  }
  return true;
}
