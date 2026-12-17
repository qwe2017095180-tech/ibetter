import 'package:material_ui/material_ui.dart';
import '../../domain/services/qingsong_board_rules.dart';

class _CategoryStyle {
  const _CategoryStyle({required this.bg, required this.fg});

  final Color bg;
  final Color fg;
}

_CategoryStyle _categoryStyle(String category) => switch (category) {
      '作业' => const _CategoryStyle(bg: Color(0xFFE6F4FE), fg: Color(0xFF0369A1)),
      '兼职' => const _CategoryStyle(bg: Color(0xFFFFF1E6), fg: Color(0xFFC2410C)),
      '比赛' => const _CategoryStyle(bg: Color(0xFFF3E8FF), fg: Color(0xFF7E22CE)),
      '活动' => const _CategoryStyle(bg: Color(0xFFE6FBF3), fg: Color(0xFF047857)),
      '志愿' => const _CategoryStyle(bg: Color(0xFFFFEAF0), fg: Color(0xFFBE123C)),
      '通知' => const _CategoryStyle(bg: Color(0xFFFEF5E6), fg: Color(0xFFB45309)),
      _ => const _CategoryStyle(bg: Color(0xFFF1F5F9), fg: Color(0xFF475569)),
    };

class AgendaCategoryBadge extends StatelessWidget {
  const AgendaCategoryBadge({super.key, required this.category});

  final String category;


  @override
  Widget build(BuildContext context) {
    final norm = normalizeNoticeCategory(category);
    final style=_categoryStyle(norm);
    final emoji = kQingsongCategoryEmojis[norm] ?? '📎';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: style.bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(emoji, style: const TextStyle(fontSize: 12)),
          const SizedBox(width: 4),
          Text(
            norm,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: style.fg,
            ),
          ),
        ],
      ),
    );
  }
}

