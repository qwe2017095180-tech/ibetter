import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme/app_colors.dart';
import '../../core/platform/native_bridge.dart';
import '../qingsong/qingsong_config.dart';
import '../qingsong/qingsong_providers.dart';
import 'local_notification_service.dart';

String notificationHealthSummary(NotificationHealthStatus? health, QingsongConfig config) {
  if (health == null) return '正在检测…';
  if (!health.available) return '暂时无法检测，点此重试';
  // Android has no universal autostart query. Only count observable problems.
  final issues = [
    !health.notificationsEnabled || !health.agendaReady || !health.habitReady,
    !health.exactAlarmAllowed,
    !health.ignoringBatteryOptimizations,
    config.useRelay && (!config.realtimeForegroundService || !health.realtimeReady),
  ].where((issue) => issue).length;
  if (issues > 0) return '有 $issues 项权限待开启，点此修复';
  if (config.useRelay && health.lastBackgroundError.isNotEmpty) return '后台检查失败，点此查看';
  return '全部正常';
}

Future<void> showNotificationHealthSheet(BuildContext context) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  backgroundColor: AppColors.surface,
  builder: (_) => const _NotificationHealthSheet(),
);

class _NotificationHealthSheet extends ConsumerStatefulWidget {
  const _NotificationHealthSheet();

  @override
  ConsumerState<_NotificationHealthSheet> createState() => _NotificationHealthSheetState();
}

class _NotificationHealthSheetState extends ConsumerState<_NotificationHealthSheet> {
  bool _busy = false;
  String? _message;

  void _refresh() {
    setState(() => _message = null);
    ref.invalidate(notificationHealthProvider);
  }

  Future<void> _open(Future<bool> Function() open) async {
    final opened = await open();
    if (!mounted) return;
    setState(() => _message = opened ? null : '无法打开设置，请在系统应用管理中找到「轻松打卡」。');
  }

  Future<void> _enableRealtime() async {
    setState(() => _busy = true);
    try {
      await ref
          .read(qingsongConfigProvider.notifier)
          .change((c) => c.copyWith(realtimeForegroundService: true));
      // Android delivers onStartCommand after the request returns.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (mounted) _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test() async {
    setState(() => _busy = true);
    try {
      final result = await ref.read(nativeBridgeProvider).scheduleNativeTestAlarm(delaySeconds: 15);
      if (!mounted) return;
      setState(() {
        _message = !result.ok
            ? '实测闹钟设置失败，请检查系统闹钟权限后重试。'
            : result.exact
            ? '已设定 15 秒后响铃，请立即按 Home 键退到桌面并锁屏验证！'
            : '已设定 15 秒后提醒，请立即退到桌面并锁屏。当前为非精确提醒，系统可能延迟送达。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _lastCheck(NotificationHealthStatus h) {
    String time(int ms) =>
        DateFormat('MM-dd HH:mm:ss').format(DateTime.fromMillisecondsSinceEpoch(ms));
    return [
      if (h.lastBackgroundError.isNotEmpty) h.lastBackgroundError,
      if (h.lastBackgroundPollAt > 0) '最近检查  ${time(h.lastBackgroundPollAt)}',
      if (h.lastBackgroundSuccessAt > 0) '最近成功  ${time(h.lastBackgroundSuccessAt)}',
      if (h.lastBackgroundPollAt == 0 &&
          h.lastBackgroundSuccessAt == 0 &&
          h.lastBackgroundError.isEmpty)
        '暂无后台联网记录',
    ].join('\n');
  }

  List<Widget> _checks(NotificationHealthStatus h, QingsongConfig config) {
    final bridge = ref.read(nativeBridgeProvider);
    final notificationOk = h.notificationsEnabled && h.agendaReady && h.habitReady;
    final channelId = !h.notificationsEnabled
        ? null
        : !h.agendaReady
        ? qingsongAgendaChannelId
        : habitRemindersChannelId;
    final realtime = config.realtimeForegroundService && h.realtimeReady;
    return [
      _CheckRow(
        title: '应用通知权限',
        ok: notificationOk,
        detail: !h.notificationsEnabled
            ? '请允许轻松打卡发送通知'
            : notificationOk
            ? '打卡与日程提醒已开启'
            : '${[if (!h.agendaReady) '日程', if (!h.habitReady) '打卡'].join('、')}提醒已关闭、静音或优先级偏低',
        action: () => _open(() => bridge.openNotificationSettings(channelId: channelId)),
      ),
      _CheckRow(
        title: '系统闹钟与精确提醒',
        ok: h.exactAlarmAllowed,
        detail: h.exactAlarmAllowed ? '允许精确安排提醒' : '未开启时，锁屏提醒可能延迟',
        action: () => _open(bridge.openExactAlarmSettings),
      ),
      _CheckRow(
        title: '电池优化白名单',
        ok: h.ignoringBatteryOptimizations,
        detail: h.ignoringBatteryOptimizations ? '已允许后台运行' : '请允许后台运行或选择「无限制」',
        action: () => _open(bridge.openBatteryOptimizationSettings),
      ),
      _CheckRow(
        title: '系统自启动与后台运行',
        detail: '需手动确认。请在系统设置中允许自启动。',
        action: () => _open(bridge.openAutoStartSettings),
      ),
      if (config.useRelay)
        _CheckRow(
          title: '后台实时推送常驻',
          ok: realtime,
          detail: !config.realtimeForegroundService
              ? '未开启，可能错过电脑实时推送'
              : h.realtimeServiceStale
              ? '超过 4 分钟未收到心跳，请重连'
              : realtime
              ? '正在运行'
              : '服务未运行，请尝试重新启动',
          button: config.realtimeForegroundService ? '重新连接' : '去开启',
          action: _busy ? null : _enableRealtime,
        ),
      const Divider(),
      const Text('最近后台检查状态', style: TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 5),
      Text(
        _lastCheck(h),
        style: TextStyle(
          fontSize: 13,
          color: h.lastBackgroundError.isEmpty ? Colors.black54 : Colors.deepOrange.shade800,
        ),
      ),
      if (h.manufacturer.isNotEmpty)
        Text(
          '${h.manufacturer}  ·  Android API ${h.sdkInt}',
          style: const TextStyle(fontSize: 12, color: Colors.black54),
        ),
      const SizedBox(height: 10),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final health = ref.watch(notificationHealthProvider);
    final config = ref.watch(qingsongConfigProvider).asData?.value ?? const QingsongConfig();
    final h = health.asData?.value;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .9),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      '通知与后台体检',
                      style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (h != null && h.available)
                        ..._checks(h, config)
                      else
                        Text(health.isLoading ? '正在检测…' : '暂时无法读取安卓系统设置，请重新检测。'),
                      if (h != null &&
                          h.available &&
                          (!h.notificationsEnabled || !h.agendaChannelEnabled))
                        const Text(
                          '请先开启日程通知，否则系统会拦截实测提醒。',
                          style: TextStyle(color: Colors.deepOrange),
                        ),
                    ],
                  ),
                ),
              ),
              if (_message != null)
                Semantics(
                  liveRegion: true,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      _message!,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              FilledButton.icon(
                onPressed: _busy ? null : _test,
                icon: const Icon(Icons.alarm),
                label: const Text('15 秒锁屏提醒实测'),
              ),
              TextButton(onPressed: _busy ? null : _refresh, child: const Text('重新检测')),
            ],
          ),
        ),
      ),
    );
  }
}

class _CheckRow extends StatelessWidget {
  const _CheckRow({
    required this.title,
    required this.detail,
    required this.action,
    this.ok,
    this.button = '去开启',
  });

  final String title;
  final String detail;
  final bool? ok;
  final String button;
  final VoidCallback? action;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 9),
    child: Row(
      children: [
        Icon(
          ok == true ? Icons.check_circle : Icons.info_outline,
          color: ok == true ? AppColors.doneShadow : Colors.orange.shade800,
          size: 22,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(detail, style: const TextStyle(fontSize: 13, color: Colors.black54)),
            ],
          ),
        ),
        if (ok != true) TextButton(onPressed: action, child: Text(ok == null ? '去检查' : button)),
      ],
    ),
  );
}
